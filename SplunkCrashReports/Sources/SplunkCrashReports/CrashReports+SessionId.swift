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

    func publish(_ fields: [String: String], onlyBeforeEnable: Bool = false) throws {
        let data = try NSKeyedArchiver.archivedData(withRootObject: fields, requiringSecureCoding: false)
        lock.withLock {
            guard !onlyBeforeEnable || !enabled else {
                return
            }

            reporter?.customData = data
        }
    }
}


/// Combines metadata and the live session ID into a single crash reporter snapshot.
#if compiler(>=6.0)
    @MainActor
#endif
final class CrashCustomDataCache {

    private let reporter: CrashReporterHandle
    private var fields: [String: String]
    private lazy var logger = DefaultLogAgent(poolName: PackageIdentifier.instance(), category: "CrashReports")

    nonisolated init(reporter: CrashReporterHandle, buildId: String?) {
        self.reporter = reporter
        fields = buildId.map { [CrashReportCustomDataKeys.buildId.rawValue: $0] } ?? [:]
    }

    nonisolated func refreshSessionId() {
        guard reporter.isEnabled else {
            return
        }

        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.publish()
            }
            return
        }

        #if compiler(>=6.0)
            MainActor.assumeIsolated { publish() }
        #else
            // A checked main thread is sufficient on Swift 5.9, where assumeIsolated requires newer OS versions.
            publish()
        #endif
    }

    nonisolated func setScreenName(_ screenName: String) {
        DispatchQueue.main.async { [weak self] in
            self?.fields[CrashReportCustomDataKeys.screenName.rawValue] = screenName
        }
    }

    nonisolated func collectDeviceStats(on queue: DispatchQueue) {
        queue.async { [weak self] in
            let disk = CrashReportDeviceStats.freeDiskSpace
            let memory = CrashReportDeviceStats.freeMemory

            DispatchQueue.main.async { [weak self] in
                guard let self else {
                    return
                }

                fields[CrashReportCustomDataKeys.battery.rawValue] = CrashReportDeviceStats.batteryLevel
                fields[CrashReportCustomDataKeys.disk.rawValue] = disk
                fields[CrashReportCustomDataKeys.memory.rawValue] = memory
                publish()
            }
        }
    }

    private func publish() {
        // Read at publication so queued writes cannot restore a session that has ended or rotated.
        fields[CrashReportCustomDataKeys.sessionId.rawValue] = reporter.sessionId
        do {
            try reporter.publish(fields)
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
