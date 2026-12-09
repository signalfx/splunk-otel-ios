//
/*
Copyright 2025 Splunk Inc.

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
import OpenTelemetryApi
@_spi(SplunkInternal) import SplunkCommon
internal import SplunkCrashReporter

package typealias CrashReportSpanEmitter = () -> SpanId
package typealias CrashReportPersistenceHandler = (
    @escaping CrashReportSpanEmitter,
    @escaping (Bool) -> Void
) -> Void

public class CrashReports {


    // MARK: - Public

    /// An instance of the Agent shared state object, which is used to obtain agent's state, e.g. a session id.
    public unowned var sharedState: AgentSharedState?

    /// An array to hold images used in active crash threads.
    var allUsedImageNames: [String] = []

    let logger = DefaultLogAgent(poolName: PackageIdentifier.instance(), category: "CrashReports")

    /// A reference to the Module's data publishing callback.
    var crashReportDataConsumer: ((CrashReportsMetadata, String) -> Void)?

    /// Requests confirmation that the emitted crash span has reached durable storage.
    package var crashReportPersistenceHandler: CrashReportPersistenceHandler?


    // MARK: - Private

    var crashReporter: SPLKPLCrashReporter?

    /// Whether ``initializeCrashReporter()`` enabled PLCrashReporter.
    ///
    /// Set once during installation.
    var isCrashReportingEnabled = false

    /// Test seams for ``initializeCrashReporter()``: a debugger can be attached to a test run, and only one
    /// PLCrashReporter can be enabled in a process. `nil` uses the real check and the real enabling.
    var debuggerCheck: (() -> Bool)?
    var enableCrashHandler: (() throws -> Void)?

    let persistenceLock = NSLock()
    var isAwaitingPersistence = false

    var crashSpanName: String = CrashReportConstants.defaultSpanName

    /// Storage of periodically sampled device data.
    private var deviceDataDictionary: [String: String] = [:]
    private var dataUpdateTimer: Timer?

    /// Serial queue for thread-safe access to deviceDataDictionary.
    private let deviceDataQueue = DispatchQueue(label: "com.splunk.crashreports.devicedata", qos: .utility)


    // MARK: - Module methods

    public required init() {}

    deinit {
        dataUpdateTimer?.invalidate()
        dataUpdateTimer = nil
    }


    // MARK: - Public methods

    public func configureCrashReporter() {
        #if os(tvOS)
            let signalHandlerType = SPLKPLCrashReporterSignalHandlerType.BSD
        #else
            let signalHandlerType = SPLKPLCrashReporterSignalHandlerType.mach
        #endif

        // Use an SDK-owned path so another crash reporter in the host app cannot read or
        // overwrite Splunk's pending report. Symbol namespacing alone does not isolate files.
        let fileManager = FileManager.default
        let crashDirectory = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SplunkCrashReports", isDirectory: true)
        try? fileManager.createDirectory(at: crashDirectory, withIntermediateDirectories: true)

        let signalConfig = SPLKPLCrashReporterConfig(
            signalHandlerType: signalHandlerType,
            symbolicationStrategy: [],
            basePath: crashDirectory.path
        )
        guard let crashReporterInstance = SPLKPLCrashReporter(configuration: signalConfig) else {
            logger.log(level: .error) {
                "PLCrashReporter failed to initialize."
            }
            return
        }

        crashReporter = crashReporterInstance
    }

    /// Check whether a crash ended the previous run of the app.
    public func reportCrashIfPresent() {

        guard crashReporter != nil else {
            logger.log(level: .warn) {
                "Could not report, crash reporter: Not Installed."
            }
            return
        }

        let didCrash = crashReporter?.hasPendingCrashReport()

        guard didCrash ?? false else {
            logger.log(level: .info) {
                "No Crash Report found."
            }
            return
        }

        guard beginPersistenceAttempt() else {
            return
        }

        do {
            allUsedImageNames.removeAll()
            let data = try crashReporter?.loadPendingCrashReportDataAndReturnError()

            // Retrieving crash reporter data.
            let report = try SPLKPLCrashReport(data: data)

            // Process the report
            let reportPayload = formatCrashReport(report: report)

            // Fetch the crash timestamp
            var timestamp = Date() // Default to now, if no sytemInfo, should not ever happen
            if let systemInfo = report.systemInfo {
                timestamp = systemInfo.timestamp
            }
            else {
                logger.log(level: .error) {
                    "CrashReporter failed to report systemInfo timestamp"
                }
            }

            requestCrashReportPersistence(
                crashReport: reportPayload,
                sharedState: sharedState,
                timestamp: timestamp
            )
        }
        catch {
            finishPersistenceAttempt()
            logger.log(level: .error) {
                "CrashReporter failed to load/parse with error: \(error)"
            }
            return
        }

        // And indicate that crash occured
        logger.log(level: .warn) {
            "A crash ended the previous execution of app."
        }
    }

    /// Starts up crash reporter if enable is true and no debugger attached.
    public func initializeCrashReporter() -> Bool {

        guard crashReporter != nil else {
            logger.log(level: .warn) {
                "Could not enable crash reporter: Not Installed"
            }
            return false
        }

        guard NSGetUncaughtExceptionHandler() == nil else {
            logger.log(level: .warn) {
                "Could not enable crash reporter: An uncaught exception handler is already installed."
            }
            return false
        }

        let debuggerAttached: Bool
        if let debuggerCheck {
            debuggerAttached = debuggerCheck()
        }
        else {
            debuggerAttached = isDebuggerAttached()
        }

        guard !debuggerAttached else {
            logger.log(level: .warn) {
                "Could not enable crash reporter: Debugger Attached."
            }
            return false
        }

        do {
            if let enableCrashHandler {
                try enableCrashHandler()
            }
            else {
                try crashReporter?.enableAndReturnError()
            }
        }
        catch {
            logger.log(level: .error) {
                "Could not enable crash reporter: \(error)"
            }
            return false
        }

        // Load CFBundleVersion. Only need to do this at install
        // as it cannot change without reloading the app
        deviceDataDictionary[CrashReportCustomDataKeys.buildId.rawValue] =
            Bundle.main.infoDictionary?["CFBundleVersion"] as? String

        isCrashReportingEnabled = true

        // async in order to load session.id
        DispatchQueue.main.async { [weak self] in
            self?.updateDeviceStats()
        }
        startPollingForDeviceStats()

        return true
    }

    // MARK: - Private methods


    /// Returns true if debugger is attached.
    private func isDebuggerAttached() -> Bool {
        var debuggerIsAttached = false

        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        var info = kinfo_proc()
        var infoSize = MemoryLayout<kinfo_proc>.size

        _ = name.withUnsafeMutableBytes { (nameBytePtr: UnsafeMutableRawBufferPointer) -> Bool in
            guard let nameBytesBlindMemory = nameBytePtr.bindMemory(to: Int32.self).baseAddress else {
                return false
            }

            return sysctl(nameBytesBlindMemory, 4, &info, &infoSize, nil, 0) != -1
        }

        if !debuggerIsAttached, (info.kp_proc.p_flag & P_TRACED) != 0 {
            debuggerIsAttached = true
        }

        return debuggerIsAttached
    }

    /// Device stats handler.
    ///
    /// This added device stats and Session ID to PLCrashReporter
    /// so that it will be included in a future crash report.
    private func updateDeviceStats() {
        deviceDataQueue.async {
            do {
                if let sessionId = self.sharedState?.sessionId {
                    self.deviceDataDictionary[CrashReportCustomDataKeys.sessionId.rawValue] = sessionId
                }
                self.deviceDataDictionary[CrashReportCustomDataKeys.battery.rawValue] = CrashReportDeviceStats.batteryLevel
                self.deviceDataDictionary[CrashReportCustomDataKeys.disk.rawValue] = CrashReportDeviceStats.freeDiskSpace
                self.deviceDataDictionary[CrashReportCustomDataKeys.memory.rawValue] = CrashReportDeviceStats.freeMemory
                let customData = try NSKeyedArchiver.archivedData(
                    withRootObject: self.deviceDataDictionary,
                    requiringSecureCoding: false
                )

                // Update crash reporter on main queue since it might touch UI-related properties
                DispatchQueue.main.async {
                    self.crashReporter?.customData = customData
                }
            }
            catch {
                // We have failed to archive the custom data dictionary.
                self.logger.log(level: .warn) {
                    "Failed to add the device stats to the crash reports data."
                }
            }
        }
    }

    public func crashReportUpdateScreenName(_ screenName: String) {
        deviceDataQueue.async {
            self.deviceDataDictionary[CrashReportCustomDataKeys.screenName.rawValue] = screenName
        }
        updateDeviceStats()
    }

    /// Device data and Session ID is collected every 5 seconds and sent to `PLCrashReporter`.
    private func startPollingForDeviceStats() {
        let repeatSeconds: Double = 5
        dataUpdateTimer = Timer.scheduledTimer(withTimeInterval: repeatSeconds, repeats: true) { _ in
            self.updateDeviceStats()
        }
    }

    func send(
        crashReport: [CrashReportKeys: Any],
        sharedState: (any AgentSharedState)?,
        timestamp: Date
    ) -> SpanId {
        let tracer = OpenTelemetry.instance
            .tracerProvider
            .get(
                instrumentationName: CrashReportConstants.instrumentationName,
                instrumentationVersion: sharedState?.agentVersion
            )

        let crashSpan = tracer.spanBuilder(spanName: crashSpanName)
            .setStartTime(time: timestamp)
            .startSpan()

        for (key, value) in crashReport {
            crashSpan.clearAndSetAttribute(key: key.rawValue, value: toAttributeValue(value))
        }

        crashSpan.end(time: timestamp)
        return crashSpan.context.spanId
    }
}


extension CrashReports {

    // MARK: - Helpers

    private func toAttributeValue(_ value: Any) -> AttributeValue {
        switch value {
        case let string as String:
            return .string(string)

        case let int as Int:
            return .int(int)

        case let double as Double:
            return .double(double)

        case let bool as Bool:
            return .bool(bool)

        default:
            return .string(String(describing: value))
        }
    }
}
