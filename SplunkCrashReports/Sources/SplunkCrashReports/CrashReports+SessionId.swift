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

    /// Lets the session observer refresh the cache without capturing the crash report module.
    package func makeSessionIdRefreshHandler() -> @Sendable () -> Void {
        { [weak customDataCache] in
            customDataCache?.refreshSessionId()
        }
    }
}


/// Owns the reporter shared by synchronous setup, pending report handling and the custom data cache.
///
/// The lock protects the reporter, enable flag and weak session provider. No caller gets the raw
/// reporter. The crash handler reads the independent snapshot published by PLCrashReporter.
final class CrashReporterHandle: @unchecked Sendable {

    private let lock = NSLock()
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

    var sessionId: String? {
        let state = lock.withLock { provider }
        return state?.currentSessionId
    }

    var customData: Data? {
        lock.withLock { reporter?.customData }
    }

    func setSessionProvider(_ state: (any AgentSharedState)?) {
        lock.withLock { provider = state }
    }

    func configure(_ config: SPLKPLCrashReporterConfig) -> Bool {
        lock.withLock {
            guard let configured = SPLKPLCrashReporter(configuration: config) else {
                return false
            }

            reporter = configured
            return true
        }
    }

    func enable() throws {
        try lock.withLock { try reporter?.enableAndReturnError() }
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

    func publish(_ data: Data) {
        lock.withLock { reporter?.customData = data }
    }
}


/// Combines metadata and the live session ID into a single crash reporter snapshot.
#if compiler(>=6.0)
    @MainActor
#endif
final class CrashCustomDataCache {

    private enum Update: Sendable {
        case buildId(String?)
        case refreshSessionId
    }

    private let reporter: CrashReporterHandle
    private var fields: [String: String] = [:]
    private lazy var logger = DefaultLogAgent(poolName: PackageIdentifier.instance(), category: "CrashReports")

    nonisolated init(reporter: CrashReporterHandle) {
        self.reporter = reporter
    }

    nonisolated func refreshSessionId() {
        guard reporter.isEnabled else {
            return
        }

        onMain(.refreshSessionId)
    }

    nonisolated func setBuildId(_ buildId: String?) {
        onMain(.buildId(buildId))
    }

    nonisolated func setScreenName(_ screenName: String) {
        DispatchQueue.main.async { [weak self] in
            self?.fields[CrashReportCustomDataKeys.screenName.rawValue] = screenName
        }
    }

    nonisolated func collectDeviceStats(on queue: DispatchQueue) {
        queue.async { [weak self] in
            let battery = CrashReportDeviceStats.batteryLevel
            let disk = CrashReportDeviceStats.freeDiskSpace
            let memory = CrashReportDeviceStats.freeMemory

            DispatchQueue.main.async { [weak self] in
                guard let self else {
                    return
                }

                fields[CrashReportCustomDataKeys.battery.rawValue] = battery
                fields[CrashReportCustomDataKeys.disk.rawValue] = disk
                fields[CrashReportCustomDataKeys.memory.rawValue] = memory
                publish()
            }
        }
    }

    private nonisolated func onMain(_ update: Update) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.apply(update)
            }
            return
        }

        #if compiler(>=6.0)
            MainActor.assumeIsolated { apply(update) }
        #else
            // A checked main thread is sufficient on Swift 5.9, where assumeIsolated requires newer OS versions.
            apply(update)
        #endif
    }

    private func apply(_ update: Update) {
        switch update {
        case let .buildId(buildId):
            fields[CrashReportCustomDataKeys.buildId.rawValue] = buildId

        case .refreshSessionId:
            publish()
        }
    }

    private func publish() {
        // Read at publication so queued writes cannot restore a session that has ended or rotated.
        fields[CrashReportCustomDataKeys.sessionId.rawValue] = reporter.sessionId
        do {
            let data = try NSKeyedArchiver.archivedData(withRootObject: fields, requiringSecureCoding: false)
            reporter.publish(data)
        }
        catch {
            logger.log(level: .warn) {
                "Failed to add the device stats to the crash reports data."
            }
        }
    }
}

#if compiler(<6.0)
    /// All cache mutation and publication runs on the checked main thread or main queue.
    extension CrashCustomDataCache: @unchecked Sendable {}
#endif
