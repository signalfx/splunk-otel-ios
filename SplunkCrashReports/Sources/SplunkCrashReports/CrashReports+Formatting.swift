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

import Foundation
internal import SplunkCrashReporter

// Report formatting extension

extension CrashReports {

    /// Report formatting.
    func formatCrashReport(report: SPLKPLCrashReport) -> [CrashReportKeys: Any] {

        var reportDict: [CrashReportKeys: Any] = [:]

        reportDict[.component] = CrashReportConstants.componentValue
        reportDict[.error] = true

        if let systemInfo = report.systemInfo {
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss ZZZZZ"
            reportDict[.crashTimestamp] = formatter.string(from: systemInfo.timestamp)
            reportDict[.currentTimestamp] = formatter.string(from: Date())
        }

        if report.hasProcessInfo {
            reportDict[.processPath] = report.processInfo.processPath
            reportDict[.isNative] = report.processInfo.native
        }

        if let signalInfo = report.signalInfo {
            reportDict[.signalName] = signalInfo.name
            updateSpanName(signalInfo.name)
            reportDict[.faultAddress] = String(signalInfo.address)
        }

        if report.hasExceptionInfo {
            reportDict[.exceptionName] = report.exceptionInfo.exceptionName ?? ""
            if let exceptionName = report.exceptionInfo.exceptionName {
                updateSpanName(exceptionName)
            }
            reportDict[.exceptionReason] = report.exceptionInfo.exceptionReason ?? ""
        }

        addCustomData(from: report, to: &reportDict)

        // Collect threads with stack frames
        let reportThreads = allThreadsFromCrashReport(report: report)
        reportDict[.threads] = threadList(threads: reportThreads)

        // Images referenced in threads
        reportDict[.images] = imageList(images: report.images)

        // App state
        reportDict[.previousAppState] = appStateHandler(report: report)

        return reportDict
    }

    func addCustomData(from report: SPLKPLCrashReport, to reportDict: inout [CrashReportKeys: Any]) {
        guard let customData = report.customData else {
            return
        }

        do {
            let unarchivedData: [String: String]?
            if #available(iOS 14.0, tvOS 14.0, macCatalyst 14.0, *) {
                unarchivedData =
                    try NSKeyedUnarchiver.unarchivedDictionary(
                        ofKeyClass: NSString.self,
                        objectClass: NSString.self,
                        from: customData
                    ) as? [String: String]
            }
            else {
                // Fallback for iOS 13 using the secure unarchiver available since iOS 11
                unarchivedData =
                    try NSKeyedUnarchiver.unarchivedObject(
                        ofClasses: [NSDictionary.self, NSString.self],
                        from: customData
                    ) as? [String: String]
            }

            if let data = unarchivedData {
                if let sessionId = data[CrashReportCustomDataKeys.sessionId.rawValue] {
                    reportDict[.sessionId] = sessionId
                }

                reportDict[.batteryLevel] = data[CrashReportCustomDataKeys.battery.rawValue]
                reportDict[.freeMemory] = data[CrashReportCustomDataKeys.memory.rawValue]
                reportDict[.freeDiskSpace] = data[CrashReportCustomDataKeys.disk.rawValue]
                reportDict[.screenName] = data[CrashReportCustomDataKeys.screenName.rawValue]
                reportDict[.buildId] = data[CrashReportCustomDataKeys.buildId.rawValue]
            }
        }
        catch {
            logger.log(level: .warn) {
                "Crash reporter could not report custom data, error: \(error)"
            }
        }
    }

    /// Updates the span name with report data.
    ///
    /// Only updates if the provided name is not empty.
    func updateSpanName(_ name: String) {
        guard !name.isEmpty else {
            return
        }

        crashSpanName = name
    }

    /// AppState handler.
    func appStateHandler(report: SPLKPLCrashReport) -> String {
        var appState = CrashReportConstants.unknownValue
        if let sharedState {
            let timebasedAppState =
                sharedState.applicationState(for: report.systemInfo.timestamp)
                ?? CrashReportConstants.unknownValue

            appState = timebasedAppState
        }
        return appState
    }
}
