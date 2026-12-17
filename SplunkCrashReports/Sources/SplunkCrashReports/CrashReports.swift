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
    public unowned var sharedState: AgentSharedState? {
        didSet { reporter.setSessionProvider(sharedState) }
    }

    /// An array to hold images used in active crash threads.
    var allUsedImageNames: [String] = []

    let logger = DefaultLogAgent(poolName: PackageIdentifier.instance(), category: "CrashReports")

    /// A reference to the Module's data publishing callback.
    var crashReportDataConsumer: ((CrashReportsMetadata, String) -> Void)?

    /// Emits the crash span and reports whether the pending report can be deleted.
    ///
    /// It reports success once the span is stored, and also when the session policy drops the span,
    /// as it does for a report with no session ID. Either way the pending report is then deleted.
    package var crashReportPersistenceHandler: CrashReportPersistenceHandler?


    // MARK: - Private

    let reporter: CrashReporterHandle
    let customDataCache: CrashCustomDataCache
    private let buildId: String?

    /// Whether ``initializeCrashReporter()`` enabled PLCrashReporter.
    ///
    /// Set once during installation, before the agent first refreshes the session ID. Tests set it
    /// to check the custom data without enabling a crash reporter.
    var isCrashReportingEnabled: Bool {
        get { reporter.isEnabled }
        set { reporter.isEnabled = newValue }
    }

    /// Test seams for ``initializeCrashReporter()``: a debugger can be attached to a test run, and only one
    /// PLCrashReporter can be enabled in a process. `nil` uses the real check and the real enabling.
    var debuggerCheck: (() -> Bool)?
    var enableCrashHandler: (() throws -> Void)?

    let persistenceLock = NSLock()
    var isAwaitingPersistence = false

    var crashSpanName: String = CrashReportConstants.defaultSpanName

    private var dataUpdateTimer: Timer?

    /// Serial queue that samples the device stats off the main thread.
    let deviceDataQueue = DispatchQueue(label: "com.splunk.crashreports.devicedata", qos: .utility)


    // MARK: - Module methods

    public required init() {
        let reporter = CrashReporterHandle()
        let buildId = Bundle.main.infoDictionary?["CFBundleVersion"] as? String
        self.reporter = reporter
        self.buildId = buildId
        customDataCache = CrashCustomDataCache(reporter: reporter, buildId: buildId)
    }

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
        guard let signalConfig, reporter.configure(signalConfig) else {
            logger.log(level: .error) {
                "PLCrashReporter failed to initialize."
            }
            return
        }
    }

    /// Check whether a crash ended the previous run of the app.
    public func reportCrashIfPresent() {

        guard reporter.isConfigured else {
            logger.log(level: .warn) {
                "Could not report, crash reporter: Not Installed."
            }
            return
        }

        guard reporter.hasPendingReport() else {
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
            let data = try reporter.loadPendingReport()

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

        guard !reporter.isEnabled else {
            return false
        }

        guard reporter.isConfigured else {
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

        seedCustomDataBeforeEnable()

        do {
            if let enableCrashHandler {
                try enableCrashHandler()
                isCrashReportingEnabled = true
            }
            else if try !reporter.enable() {
                return false
            }
        }
        catch {
            logger.log(level: .error) {
                "Could not enable crash reporter: \(error)"
            }
            return false
        }

        DispatchQueue.main.async { [weak customDataCache, deviceDataQueue] in
            customDataCache?.collectDeviceStats(on: deviceDataQueue)
        }
        startPollingForDeviceStats()

        return true
    }

    // MARK: - Private methods


    /// Stages metadata that the native reporter copies before registering its fatal handlers.
    private func seedCustomDataBeforeEnable() {
        var fields: [String: String] = [:]
        fields[CrashReportCustomDataKeys.buildId.rawValue] = buildId
        fields[CrashReportCustomDataKeys.sessionId.rawValue] = reporter.sessionId

        guard !fields.isEmpty else {
            return
        }

        do {
            try reporter.publish(fields, onlyBeforeEnable: true)
        }
        catch {
            logger.log(level: .warn) {
                "Failed to cache initial metadata for crash reports."
            }
        }
    }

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

    public func crashReportUpdateScreenName(_ screenName: String) {
        customDataCache.setScreenName(screenName)
        customDataCache.collectDeviceStats(on: deviceDataQueue)
    }

    /// Device data and Session ID is collected every 5 seconds and sent to PLCrashReporter.
    private func startPollingForDeviceStats() {
        let repeatSeconds: Double = 5
        dataUpdateTimer = Timer.scheduledTimer(
            withTimeInterval: repeatSeconds,
            repeats: true
        ) { [weak customDataCache, deviceDataQueue] _ in
            customDataCache?.collectDeviceStats(on: deviceDataQueue)
        }
    }

    func send(
        crashReport: [CrashReportKeys: Any],
        sharedState: (any AgentSharedState)?,
        timestamp: Date,
        tracerProvider: (any TracerProvider)? = nil
    ) -> SpanId {
        let tracer = (tracerProvider ?? OpenTelemetry.instance.tracerProvider)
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

        // The session ID stamped at span start belongs to the reporting launch, not the crash.
        if crashReport[.sessionId] == nil {
            crashSpan.setAttribute(key: CrashReportKeys.sessionId.rawValue, value: nil)

            logger.log(level: .debug) {
                "The pending crash report has no session ID, so it is dropped."
            }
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
