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
import OpenTelemetryApi
import XCTest

@testable import SplunkCommon
@_spi(SplunkInternal) @testable import SplunkCrashReports

/// Tests for `initializeCrashReporter` and `crashReportUpdateScreenName` in `CrashReports.swift`,
/// and `appStateHandler` in `CrashReports+Formatting.swift`.
///
/// `appStateHandler(report:)` requires a `PLCrashReport` instance and
/// can only be fully tested with real crash data. The shared-state
/// integration is verified via mock instead.
final class CrashReportsLifecycleTests: XCTestCase {

    // MARK: - initializeCrashReporter

    func testInitializeWithoutConfigureReturnsFalse() {
        let crashReports = CrashReports()

        // crashReporter is nil because configureCrashReporter was not called
        let result = crashReports.initializeCrashReporter()

        XCTAssertFalse(result)
    }

    func testInitializeAfterConfigureDoesNotCrash() {
        let crashReports = CrashReports()
        crashReports.configureCrashReporter()

        // Result depends on environment: false when a debugger is attached
        // (Xcode), true in CI where no debugger is present. Both are valid.
        _ = crashReports.initializeCrashReporter()
    }

    func testInitializePreservesExistingExceptionHandler() {
        let previousHandler = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler(testUncaughtExceptionHandler)

        defer {
            NSSetUncaughtExceptionHandler(previousHandler)
        }

        let crashReports = CrashReports()
        crashReports.configureCrashReporter()

        let result = crashReports.initializeCrashReporter()

        XCTAssertFalse(result)
        XCTAssertNotNil(NSGetUncaughtExceptionHandler())
    }

    // MARK: - crashReportUpdateScreenName

    func testUpdateScreenNameDoesNotThrow() {
        let crashReports = CrashReports()

        XCTAssertNoThrow(crashReports.crashReportUpdateScreenName("HomeScreen"))
    }

    func testUpdateScreenNameWithEmptyStringDoesNotThrow() {
        let crashReports = CrashReports()

        XCTAssertNoThrow(crashReports.crashReportUpdateScreenName(""))
    }

    func testUpdateScreenNameWithoutConfigureDoesNotThrow() {
        let crashReports = CrashReports()

        // Without configure, crashReporter is nil so customData is never set,
        // but the method should still not crash.
        XCTAssertNoThrow(crashReports.crashReportUpdateScreenName("Settings"))
    }

    // MARK: - Shared State Integration

    func testSharedStateSessionIdIsAccessible() {
        let crashReports = CrashReports()
        let mockState = MockLifecycleSharedState()
        mockState.sessionId = "lifecycle-session-456"

        crashReports.sharedState = mockState

        XCTAssertEqual(crashReports.sharedState?.sessionId, "lifecycle-session-456")
    }

    func testSharedStateAgentVersionIsAccessible() {
        let crashReports = CrashReports()
        let mockState = MockLifecycleSharedState()
        mockState.agentVersion = "2.5.0"

        crashReports.sharedState = mockState

        XCTAssertEqual(crashReports.sharedState?.agentVersion, "2.5.0")
    }

    func testSharedStateApplicationStateReturnsValue() {
        let crashReports = CrashReports()
        let mockState = MockLifecycleSharedState()

        crashReports.sharedState = mockState

        let appState = crashReports.sharedState?.applicationState(for: Date())
        XCTAssertEqual(appState, "foreground")
    }

    func testSharedStateNilByDefault() {
        let crashReports = CrashReports()

        XCTAssertNil(crashReports.sharedState)
    }

    func testDeviceStatsRemoveCachedIdOnEnd() {
        let crashReports = CrashReports()
        let mockState = MockLifecycleSharedState()
        mockState.sessionId = "stale-session-id"

        crashReports.configureCrashReporter()
        crashReports.sharedState = mockState
        crashReports.crashReportUpdateScreenName("Home")

        let sessionIdKey = CrashReportCustomDataKeys.sessionId.rawValue
        let cachedSessionExpectation = expectation(
            for: NSPredicate { _, _ in
                self.customData(from: crashReports)?[sessionIdKey] == "stale-session-id"
            },
            evaluatedWith: crashReports
        )
        wait(for: [cachedSessionExpectation], timeout: 2)

        mockState.sessionId = ""
        crashReports.crashReportUpdateScreenName("Home")

        let removedSessionExpectation = expectation(
            for: NSPredicate { _, _ in
                guard let customData = self.customData(from: crashReports) else {
                    return false
                }

                return customData[sessionIdKey] == nil
            },
            evaluatedWith: crashReports
        )
        wait(for: [removedSessionExpectation], timeout: 2)

        XCTAssertNil(customData(from: crashReports)?[sessionIdKey])
    }

    func testRefreshCachedIdFollowsSessionChanges() {
        let crashReports = CrashReports()
        let mockState = MockLifecycleSharedState()

        // Stands in for `initializeCrashReporter()`, which would enable a real crash handler.
        crashReports.configureCrashReporter()
        crashReports.isCrashReportingEnabled = true
        crashReports.sharedState = mockState

        mockState.sessionId = "first-session-id"
        crashReports.refreshCachedSessionId()
        waitForCachedSessionId("first-session-id", in: crashReports)

        mockState.sessionId = "second-session-id"
        crashReports.refreshCachedSessionId()
        waitForCachedSessionId("second-session-id", in: crashReports)

        mockState.sessionId = ""
        crashReports.refreshCachedSessionId()
        waitForCachedSessionId(nil, in: crashReports)
    }

    func testOffMainRefreshReachesCrashReporter() {
        let crashReports = CrashReports()
        let mockState = MockLifecycleSharedState()
        mockState.sessionId = "background-session-id"

        crashReports.configureCrashReporter()
        crashReports.isCrashReportingEnabled = true
        crashReports.sharedState = mockState

        let refresh = crashReports.makeSessionIdRefreshHandler()
        let refreshExpectation = expectation(description: "Refreshed on a background queue")
        DispatchQueue.global(qos: .utility)
            .async {
                refresh()
                refreshExpectation.fulfill()
            }
        wait(for: [refreshExpectation], timeout: 2)

        waitForCachedSessionId("background-session-id", in: crashReports)
    }

    func testQueuedRefreshDoesNotRestoreEndedId() throws {
        XCTAssertTrue(Thread.isMainThread)
        let crashReports = CrashReports()
        let mockState = MockLifecycleSharedState()
        mockState.sessionId = "ended-session-id"
        crashReports.configureCrashReporter()
        crashReports.isCrashReportingEnabled = true
        crashReports.sharedState = mockState
        crashReports.refreshCachedSessionId()
        let sessionIdKey = CrashReportCustomDataKeys.sessionId.rawValue
        XCTAssertEqual(customData(from: crashReports)?[sessionIdKey], "ended-session-id")

        let refresh = crashReports.makeSessionIdRefreshHandler()
        let enqueued = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility)
            .async {
                refresh()
                enqueued.signal()
            }
        XCTAssertEqual(enqueued.wait(timeout: .now() + 2), .success)

        mockState.sessionId = ""
        crashReports.refreshCachedSessionId()
        XCTAssertNil(try XCTUnwrap(customData(from: crashReports))[sessionIdKey])

        let drained = expectation(description: "The queued refresh has run")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 2)
        XCTAssertNil(try XCTUnwrap(customData(from: crashReports))[sessionIdKey])
    }

    func testRefreshCachedIdNoWriteWhenCrashOff() {
        let crashReports = CrashReports()
        let mockState = MockLifecycleSharedState()
        mockState.sessionId = "unreported-session-id"

        // Configured but not enabled, as when the configuration turns crash reporting off.
        crashReports.configureCrashReporter()
        crashReports.sharedState = mockState

        crashReports.refreshCachedSessionId()

        let drainExpectation = expectation(description: "Main queue drained")
        DispatchQueue.main.async {
            drainExpectation.fulfill()
        }
        wait(for: [drainExpectation], timeout: 2)

        XCTAssertNil(crashReports.reporter.customData, "A crash reporter that is not enabled got custom data.")
    }

    func testQueuedDeviceStatsKeepsNewId() throws {
        let crashReports = CrashReports()
        let mockState = MockLifecycleSharedState()
        mockState.sessionId = "previous-session-id"

        crashReports.configureCrashReporter()
        crashReports.isCrashReportingEnabled = true
        crashReports.sharedState = mockState

        // Let disk and memory sampling finish while the previous session is current.
        // The battery sample and cache publication still wait on the main queue.
        crashReports.crashReportUpdateScreenName("Home")
        crashReports.deviceDataQueue.sync {}

        let sessionIdKey = CrashReportCustomDataKeys.sessionId.rawValue
        mockState.sessionId = "current-session-id"
        crashReports.refreshCachedSessionId()
        XCTAssertEqual(customData(from: crashReports)?[sessionIdKey], "current-session-id")

        let batteryKey = CrashReportCustomDataKeys.battery.rawValue
        let statsExpectation = expectation(
            for: NSPredicate { _, _ in
                self.customData(from: crashReports)?[batteryKey] != nil
            },
            evaluatedWith: crashReports
        )
        wait(for: [statsExpectation], timeout: 2)

        // Runs after every write queued on the main queue so far.
        let drainExpectation = expectation(description: "Main queue drained")
        DispatchQueue.main.async {
            drainExpectation.fulfill()
        }
        wait(for: [drainExpectation], timeout: 2)

        let cachedData = try XCTUnwrap(customData(from: crashReports))
        XCTAssertEqual(cachedData[sessionIdKey], "current-session-id", "The queued update restored the previous session ID")
        XCTAssertEqual(cachedData[CrashReportCustomDataKeys.screenName.rawValue], "Home")
        XCTAssertNotNil(cachedData[CrashReportCustomDataKeys.disk.rawValue])
        XCTAssertNotNil(cachedData[CrashReportCustomDataKeys.memory.rawValue])
    }

    func testSessionlessCrashSpanHasNoSessionId() throws {
        let previousProvider = OpenTelemetry.instance.tracerProvider
        let provider = RecordingTracerProvider(stampedSessionId: "0123456789abcdef0123456789abcdef")
        OpenTelemetry.registerTracerProvider(tracerProvider: provider)
        defer {
            OpenTelemetry.registerTracerProvider(tracerProvider: previousProvider)
        }

        _ = CrashReports()
            .send(
                crashReport: [.screenName: "Home"],
                sharedState: MockLifecycleSharedState(),
                timestamp: Date()
            )

        let span = try XCTUnwrap(provider.tracer.spans.first)
        XCTAssertNil(span.attributes[CrashReportKeys.sessionId.rawValue])
        XCTAssertEqual(span.attributes[CrashReportKeys.screenName.rawValue], .string("Home"))
    }

    func testCrashSpanKeepsCrashedSessionId() throws {
        let previousProvider = OpenTelemetry.instance.tracerProvider
        let provider = RecordingTracerProvider(stampedSessionId: "0123456789abcdef0123456789abcdef")
        OpenTelemetry.registerTracerProvider(tracerProvider: provider)
        defer {
            OpenTelemetry.registerTracerProvider(tracerProvider: previousProvider)
        }

        _ = CrashReports()
            .send(
                crashReport: [.sessionId: "fedcba9876543210fedcba9876543210"],
                sharedState: MockLifecycleSharedState(),
                timestamp: Date()
            )

        let span = try XCTUnwrap(provider.tracer.spans.first)
        XCTAssertEqual(span.attributes[CrashReportKeys.sessionId.rawValue], .string("fedcba9876543210fedcba9876543210"))
    }


    // MARK: - Helpers

    /// Waits until the crash reporter's custom data holds the expected session ID, or none.
    private func waitForCachedSessionId(_ sessionId: String?, in crashReports: CrashReports) {
        let sessionIdKey = CrashReportCustomDataKeys.sessionId.rawValue
        let cachedExpectation = expectation(
            for: NSPredicate { _, _ in
                guard let customData = self.customData(from: crashReports) else {
                    return false
                }

                return customData[sessionIdKey] == sessionId
            },
            evaluatedWith: crashReports
        )
        wait(for: [cachedExpectation], timeout: 2)
    }

    private func customData(from crashReports: CrashReports) -> [String: String]? {
        guard let data = crashReports.reporter.customData else {
            return nil
        }

        return try? NSKeyedUnarchiver.unarchivedObject(
            ofClasses: [NSDictionary.self, NSString.self],
            from: data
        ) as? [String: String]
    }
}

private func testUncaughtExceptionHandler(_: NSException) {}


// MARK: - Test Support

final class MockLifecycleSharedState: AgentSharedState, @unchecked Sendable {
    var sessionId: String = "mock-session-id"
    var sessionMetadata: String?
    var agentVersion: String = "1.0.0"

    func applicationState(for _: Date) -> String? {
        "foreground"
    }
}
