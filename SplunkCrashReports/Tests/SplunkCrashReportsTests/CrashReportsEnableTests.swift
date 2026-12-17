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

import Foundation
import XCTest

@_spi(SplunkInternal) @testable import SplunkCrashReports

/// Tests for the outcome of `initializeCrashReporter`.
///
/// The tests replace the debugger check and the enabling of PLCrashReporter, because only one
/// reporter can be enabled in a process and a debugger can be attached to a test run.
final class CrashReportsEnableTests: XCTestCase {

    // MARK: - initializeCrashReporter

    /// `refreshCachedSessionId()` writes nothing until this flag is set, so a refactor that drops the
    /// write would leave the session ID in the crash report up to five seconds behind.
    func testSuccessfulEnableSetsCrashReporting() {
        let previousHandler = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler(nil)

        defer {
            NSSetUncaughtExceptionHandler(previousHandler)
        }

        let crashReports = CrashReports()
        crashReports.configureCrashReporter()

        // Only one PLCrashReporter can be enabled in a process, and a debugger can be attached to a test run.
        var enableCount = 0
        crashReports.debuggerCheck = { false }
        crashReports.enableCrashHandler = { enableCount += 1 }
        XCTAssertFalse(crashReports.isCrashReportingEnabled)

        XCTAssertTrue(crashReports.initializeCrashReporter())

        XCTAssertTrue(crashReports.isCrashReportingEnabled)
        XCTAssertFalse(crashReports.initializeCrashReporter())
        XCTAssertEqual(enableCount, 1)
    }

    @MainActor
    func testReconfigurePreservesCrashMetadata() throws {
        let previousHandler = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler(nil)
        defer { NSSetUncaughtExceptionHandler(previousHandler) }

        let crashReports = CrashReports()
        let sharedState = MockLifecycleSharedState()
        crashReports.configureCrashReporter()
        crashReports.sharedState = sharedState
        crashReports.debuggerCheck = { false }
        crashReports.enableCrashHandler = { [weak crashReports] in
            let crashReports = try XCTUnwrap(crashReports)
            let stagedData = try XCTUnwrap(crashReports.reporter.customData)
            crashReports.configureCrashReporter()
            XCTAssertEqual(crashReports.reporter.customData, stagedData)
        }

        XCTAssertTrue(crashReports.initializeCrashReporter())
        crashReports.refreshCachedSessionId()
        let enabledData = try XCTUnwrap(crashReports.reporter.customData)
        crashReports.configureCrashReporter()
        XCTAssertEqual(crashReports.reporter.customData, enabledData)

        sharedState.sessionId = "rotated-session-id"
        crashReports.refreshCachedSessionId()
        let refreshedData = try XCTUnwrap(crashReports.reporter.customData)
        let fields =
            try NSKeyedUnarchiver.unarchivedObject(
                ofClasses: [NSDictionary.self, NSString.self],
                from: refreshedData
            ) as? [String: String]
        XCTAssertEqual(fields?[CrashReportCustomDataKeys.sessionId.rawValue], sharedState.sessionId)
    }

    func testFailedEnableKeepsCrashReportingOff() {
        let previousHandler = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler(nil)

        defer {
            NSSetUncaughtExceptionHandler(previousHandler)
        }

        let crashReports = CrashReports()
        crashReports.configureCrashReporter()
        crashReports.debuggerCheck = { false }
        crashReports.enableCrashHandler = { throw CocoaError(.featureUnsupported) }

        XCTAssertFalse(crashReports.initializeCrashReporter())
        XCTAssertFalse(crashReports.isCrashReportingEnabled)
    }

    func testAttachedDebuggerLeavesCrashReportingOff() {
        let previousHandler = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler(nil)

        defer {
            NSSetUncaughtExceptionHandler(previousHandler)
        }

        let crashReports = CrashReports()
        crashReports.configureCrashReporter()

        var enableCount = 0
        crashReports.debuggerCheck = { true }
        crashReports.enableCrashHandler = { enableCount += 1 }

        XCTAssertFalse(crashReports.initializeCrashReporter())
        XCTAssertEqual(enableCount, 0)
        XCTAssertFalse(crashReports.isCrashReportingEnabled)
    }
}
