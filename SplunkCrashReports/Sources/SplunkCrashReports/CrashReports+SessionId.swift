//
/*
Copyright 2026 Splunk Inc.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

internal import CiscoLogger
import Foundation
@_spi(SplunkInternal) import SplunkCommon
internal import SplunkCrashReporter

extension CrashReports {

    /// Refreshes the session ID cached for a future crash report.
    ///
    /// On main the update completes before returning. Off main it runs on the main queue.
    /// While crash reporting is disabled, it does nothing.
    @_spi(SplunkInternal)
    public func refreshCachedSessionId() {
        customDataCache.refreshSessionId()
    }

    /// Publishes the committed session ID before session persistence can call app code.
    ///
    /// The session invokes this under its queue. Only the reporter lock is taken here.
    package func makeSessionIdPublisher() -> @Sendable (String?) -> Void {
        { [weak reporter] id in
            do {
                try reporter?.publishCommittedSessionId(id)
            }
            catch {
                CrashCustomDataCache.logPublicationFailure()
            }
        }
    }
}


/// Owns the reporter shared by synchronous setup, pending report handling and the custom data cache.
///
/// The lock protects the reporter, cached fields, session ID source, weak provider and enable flag.
/// The provider is called outside the lock because it can take the session queue. The crash handler
/// reads the independent snapshot published by PLCrashReporter.
final class CrashReporterHandle: @unchecked Sendable {

    private enum SessionId {
        case provider
        case committed(String?)
    }

    private let lock = NSLock()
    private var fields: [String: String]
    private var sessionIdSource = SessionId.provider
    private var reporter: SPLKPLCrashReporter?
    private weak var provider: (any AgentSharedState)?
    private var enabled = false

    var isEnabled: Bool {
        get { lock.withLock { enabled } }
        set { lock.withLock { enabled = newValue } }
    }

    var isConfigured: Bool {
        lock.withLock { reporter != nil }
    }

    var customData: Data? {
        lock.withLock { reporter?.customData }
    }

    init(buildId: String?) {
        fields = buildId.map { [CrashReportCustomDataKeys.buildId.rawValue: $0] } ?? [:]
    }

    func setSessionProvider(_ state: (any AgentSharedState)?) {
        lock.withLock { provider = state }
    }

    func configure(_ config: SPLKPLCrashReporterConfig) -> Bool {
        lock.withLock {
            // The configured instance owns the staged metadata and eventually the fatal writer.
            guard reporter == nil else {
                return true
            }

            guard let configured = SPLKPLCrashReporter(configuration: config) else {
                return false
            }

            reporter = configured
            return true
        }
    }

    func enable() throws -> Bool {
        try lock.withLock {
            guard !enabled, let reporter else {
                return false
            }

            try reporter.enableAndReturnError()
            enabled = true
            return true
        }
    }

    func hasPendingReport() -> Bool {
        lock.withLock { reporter?.hasPendingCrashReport() ?? false }
    }

    func loadPendingReport() throws -> Data? {
        try lock.withLock { try reporter?.loadPendingCrashReportDataAndReturnError() }
    }

    func purgePendingReport() {
        lock.withLock { _ = reporter?.purgePendingCrashReport() }
    }

    func stageBeforeEnable() throws {
        let fallbackId = fallbackSessionId()
        try lock.withLock {
            guard !enabled else {
                return
            }

            try publishLocked(fallbackId: fallbackId, skipEmpty: true)
        }
    }

    func refreshSessionId() throws {
        let fallbackId = fallbackSessionId()
        try lock.withLock {
            guard enabled else {
                return
            }

            try publishLocked(fallbackId: fallbackId)
        }
    }

    func setScreenName(_ screenName: String) {
        lock.withLock { fields[CrashReportCustomDataKeys.screenName.rawValue] = screenName }
    }

    func publishDeviceStats(battery: String, disk: String, memory: String) throws {
        let fallbackId = fallbackSessionId()
        try lock.withLock {
            fields[CrashReportCustomDataKeys.battery.rawValue] = battery
            fields[CrashReportCustomDataKeys.disk.rawValue] = disk
            fields[CrashReportCustomDataKeys.memory.rawValue] = memory
            try publishLocked(fallbackId: fallbackId)
        }
    }

    func publishCommittedSessionId(_ id: String?) throws {
        try lock.withLock {
            sessionIdSource = .committed(id)
            if enabled {
                try publishLocked()
            }
        }
    }

    private func fallbackSessionId() -> String? {
        let state = lock.withLock { () -> (any AgentSharedState)? in
            guard case .provider = sessionIdSource else {
                return nil
            }

            return provider
        }

        return state?.currentSessionId
    }

    private func publishLocked(fallbackId: String? = nil, skipEmpty: Bool = false) throws {
        guard let reporter else {
            return
        }

        var snapshot = fields
        // A device sample can arrive after a transition. Only the session writer can
        // replace the committed ID, including clearing it when the session ends.
        switch sessionIdSource {
        case .provider:
            snapshot[CrashReportCustomDataKeys.sessionId.rawValue] = fallbackId

        case let .committed(id):
            snapshot[CrashReportCustomDataKeys.sessionId.rawValue] = id
        }

        guard !skipEmpty || !snapshot.isEmpty else {
            return
        }

        reporter.customData = try NSKeyedArchiver.archivedData(withRootObject: snapshot, requiringSecureCoding: false)
    }
}


/// Schedules metadata collection and publishes through the synchronized reporter handle.
final class CrashCustomDataCache: Sendable {

    @MainActor
    private static let logger = DefaultLogAgent(poolName: PackageIdentifier.instance(), category: "CrashReports")

    private let reporter: CrashReporterHandle

    init(reporter: CrashReporterHandle) {
        self.reporter = reporter
    }

    func refreshSessionId() {
        guard reporter.isEnabled else {
            return
        }

        if Thread.isMainThread {
            publishSessionId()
        }
        else {
            DispatchQueue.main.async { [weak self] in
                self?.publishSessionId()
            }
        }
    }

    func setScreenName(_ screenName: String) {
        DispatchQueue.main.async { [weak reporter] in
            reporter?.setScreenName(screenName)
        }
    }

    func collectDeviceStats(on queue: DispatchQueue) {
        queue.async { [weak self] in
            self?.sampleDeviceStats()
        }
    }

    /// Samples disk and memory on the device data queue.
    ///
    /// The battery read and publication run on main.
    func sampleDeviceStats() {
        let disk = CrashReportDeviceStats.freeDiskSpace
        let memory = CrashReportDeviceStats.freeMemory

        DispatchQueue.main.async { [weak reporter] in
            guard let reporter else {
                return
            }

            let battery = CrashReportDeviceStats.batteryLevel
            do {
                try reporter.publishDeviceStats(battery: battery, disk: disk, memory: memory)
            }
            catch {
                Self.logPublicationFailure()
            }
        }
    }

    private func publishSessionId() {
        do {
            try reporter.refreshSessionId()
        }
        catch {
            Self.logPublicationFailure()
        }
    }

    static func logPublicationFailure() {
        DispatchQueue.main.async {
            logger.log(level: .warn) {
                "Failed to cache crash report metadata."
            }
        }
    }
}
