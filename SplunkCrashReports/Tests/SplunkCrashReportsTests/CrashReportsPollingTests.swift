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

@testable import SplunkCrashReports

final class CrashReportsPollingTests: XCTestCase {

    @MainActor
    func testOffMainInstallPollsMetadata() async throws {
        let previousHandler = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler(nil)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        defer {
            release.signal()
            XCTAssertEqual(finished.wait(timeout: .now() + 3), .success)
            NSSetUncaughtExceptionHandler(previousHandler)
        }

        let state = MockAgentSharedState()
        let initialId = "install-session"
        state.sessionId = initialId

        let installedReporter: CrashReporterHandle? = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility)
                .async {
                    defer { finished.signal() }
                    let crashReports = CrashReports()
                    crashReports.sharedState = state
                    crashReports.configureCrashReporter()
                    crashReports.debuggerCheck = { false }
                    crashReports.enableCrashHandler = {}
                    let installed = crashReports.initializeCrashReporter()
                    continuation.resume(returning: installed ? crashReports.reporter : nil)

                    // Keep the instance alive on a worker that cannot drain a run-loop timer.
                    withExtendedLifetime(crashReports) {
                        _ = release.wait(timeout: .now() + 20)
                    }
                }
        }
        let reporter = try XCTUnwrap(installedReporter)
        let first = metadataSample(of: reporter, sessionId: initialId)
        let firstResult = await XCTWaiter.fulfillment(of: [first], timeout: 4)
        XCTAssertEqual(firstResult, .completed)

        let nextId = "polled-session"
        state.sessionId = nextId
        let next = metadataSample(of: reporter, sessionId: nextId)
        let nextResult = await XCTWaiter.fulfillment(of: [next], timeout: 8)
        XCTAssertEqual(nextResult, .completed)
    }

    private func metadataSample(of reporter: CrashReporterHandle, sessionId: String) -> XCTestExpectation {
        expectation(
            for: NSPredicate { _, _ in
                guard let data = reporter.customData, let values = try? decodeCrashCustomData(from: data) else {
                    return false
                }

                return values[CrashReportCustomDataKeys.battery.rawValue] != nil
                    && values[CrashReportCustomDataKeys.sessionId.rawValue] == sessionId
            },
            evaluatedWith: reporter
        )
    }
}
