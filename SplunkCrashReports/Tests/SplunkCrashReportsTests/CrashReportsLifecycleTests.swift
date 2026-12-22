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
        let mockState = MockAgentSharedState()
        defer { withExtendedLifetime(mockState) {} }
        mockState.sessionId = "lifecycle-session-456"

        crashReports.sharedState = mockState

        XCTAssertEqual(crashReports.sharedState?.sessionId, "lifecycle-session-456")
    }

    func testSharedStateAgentVersionIsAccessible() {
        let crashReports = CrashReports()
        let mockState = MockAgentSharedState()
        defer { withExtendedLifetime(mockState) {} }
        mockState.agentVersion = "2.5.0"

        crashReports.sharedState = mockState

        XCTAssertEqual(crashReports.sharedState?.agentVersion, "2.5.0")
    }

    func testSharedStateApplicationStateReturnsValue() {
        let crashReports = CrashReports()
        let mockState = MockAgentSharedState()
        defer { withExtendedLifetime(mockState) {} }

        crashReports.sharedState = mockState

        let appState = crashReports.sharedState?.applicationState(for: Date())
        XCTAssertEqual(appState, "foreground")
    }

    func testSharedStateNilByDefault() {
        let crashReports = CrashReports()

        XCTAssertNil(crashReports.sharedState)
    }

    func testDeviceStatsRemoveEndedId() {
        let mockState = MockAgentSharedState()
        defer { withExtendedLifetime(mockState) {} }
        mockState.sessionId = "stale-session-id"

        let crashReports = makeCrashCacheReporter(sharedState: mockState, reportingEnabled: false)
        crashReports.crashReportUpdateScreenName("Home")

        let sessionIdKey = CrashReportCustomDataKeys.sessionId.rawValue
        waitForCachedSessionId("stale-session-id", in: crashReports)

        mockState.sessionId = ""
        crashReports.crashReportUpdateScreenName("Home")
        waitForCachedSessionId(nil, in: crashReports)

        XCTAssertNil(readCrashCustomData(in: crashReports)?[sessionIdKey])
    }

    func testRefreshFollowsSessionChanges() {
        let mockState = MockAgentSharedState()
        defer { withExtendedLifetime(mockState) {} }

        let crashReports = makeCrashCacheReporter(sharedState: mockState)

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

    func testOffMainRefreshCachesId() {
        let mockState = MockAgentSharedState()
        defer { withExtendedLifetime(mockState) {} }
        mockState.sessionId = "background-session-id"

        let crashReports = makeCrashCacheReporter(sharedState: mockState)

        let cache = crashReports.customDataCache
        let refreshExpectation = expectation(description: "Refreshed on a background queue")
        DispatchQueue.global(qos: .utility)
            .async {
                cache.refreshSessionId()
                refreshExpectation.fulfill()
            }
        wait(for: [refreshExpectation], timeout: 2)

        waitForCachedSessionId("background-session-id", in: crashReports)
    }

    @MainActor
    func testMainThreadRefreshFromCustomExecutorIsSynchronous() async throws {
        guard #available(iOS 17.0, tvOS 17.0, macCatalyst 17.0, *) else {
            throw XCTSkip("Custom executor test requires the ExecutorJob API.")
        }

        let mockState = MockAgentSharedState()
        defer { withExtendedLifetime(mockState) {} }
        mockState.sessionId = "custom-executor-session"

        let crashReports = makeCrashCacheReporter(sharedState: mockState)
        let probe = MainBackedCrashCacheProbe()
        let (isMainThread, customData) = await probe.refresh(
            crashReports.customDataCache,
            reporter: crashReports.reporter
        )

        XCTAssertTrue(isMainThread)
        let fields = try decodeCrashCustomData(from: XCTUnwrap(customData))
        XCTAssertEqual(fields?[CrashReportCustomDataKeys.sessionId.rawValue], "custom-executor-session")
    }

    func testQueuedRefreshOmitsEndedId() throws {
        XCTAssertTrue(Thread.isMainThread)
        let mockState = MockAgentSharedState()
        defer { withExtendedLifetime(mockState) {} }
        mockState.sessionId = "ended-session-id"
        let crashReports = makeCrashCacheReporter(sharedState: mockState)
        crashReports.refreshCachedSessionId()
        let sessionIdKey = CrashReportCustomDataKeys.sessionId.rawValue
        XCTAssertEqual(readCrashCustomData(in: crashReports)?[sessionIdKey], "ended-session-id")

        let cache = crashReports.customDataCache
        let enqueued = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility)
            .async {
                cache.refreshSessionId()
                enqueued.signal()
            }
        XCTAssertEqual(enqueued.wait(timeout: .now() + 2), .success)

        mockState.sessionId = ""
        crashReports.refreshCachedSessionId()
        XCTAssertNil(try XCTUnwrap(readCrashCustomData(in: crashReports))[sessionIdKey])

        let drained = expectation(description: "The queued refresh has run")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 2)
        XCTAssertNil(try XCTUnwrap(readCrashCustomData(in: crashReports))[sessionIdKey])
    }

    func testDisabledRefreshWritesNothing() {
        let mockState = MockAgentSharedState()
        defer { withExtendedLifetime(mockState) {} }
        mockState.sessionId = "unreported-session-id"

        // Configured but not enabled, as when the configuration turns crash reporting off.
        let crashReports = makeCrashCacheReporter(sharedState: mockState, reportingEnabled: false)

        crashReports.refreshCachedSessionId()

        let drainExpectation = expectation(description: "Main queue drained")
        DispatchQueue.main.async {
            drainExpectation.fulfill()
        }
        wait(for: [drainExpectation], timeout: 2)

        XCTAssertNil(crashReports.reporter.customData, "A crash reporter that is not enabled got custom data.")
    }

    func testQueuedDeviceStatsKeepsNewId() throws {
        let mockState = MockAgentSharedState()
        defer { withExtendedLifetime(mockState) {} }
        mockState.sessionId = "previous-session-id"

        let crashReports = makeCrashCacheReporter(sharedState: mockState)

        // Let disk and memory sampling finish while the previous session is current.
        // The battery sample and cache publication still wait on the main queue.
        crashReports.crashReportUpdateScreenName("Home")
        crashReports.deviceDataQueue.sync {}

        let sessionIdKey = CrashReportCustomDataKeys.sessionId.rawValue
        mockState.sessionId = "current-session-id"
        crashReports.refreshCachedSessionId()
        XCTAssertEqual(readCrashCustomData(in: crashReports)?[sessionIdKey], "current-session-id")

        let batteryKey = CrashReportCustomDataKeys.battery.rawValue
        let statsExpectation = expectation(
            for: NSPredicate { _, _ in
                readCrashCustomData(in: crashReports)?[batteryKey] != nil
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

        let cachedData = try XCTUnwrap(readCrashCustomData(in: crashReports))
        XCTAssertEqual(cachedData[sessionIdKey], "current-session-id", "The queued update restored the previous session ID")
        XCTAssertEqual(cachedData[CrashReportCustomDataKeys.screenName.rawValue], "Home")
        XCTAssertNotNil(cachedData[CrashReportCustomDataKeys.disk.rawValue])
        XCTAssertNotNil(cachedData[CrashReportCustomDataKeys.memory.rawValue])
    }

    func testSessionlessCrashSpanHasNoSessionId() throws {
        let provider = RecordingTracerProvider(stampedSessionId: "0123456789abcdef0123456789abcdef")

        _ = CrashReports()
            .send(
                crashReport: [.screenName: "Home"],
                sharedState: MockAgentSharedState(),
                timestamp: Date(),
                tracerProvider: provider
            )

        let span = try XCTUnwrap(provider.tracer.spans.first)
        XCTAssertNil(span.attributes[CrashReportKeys.sessionId.rawValue])
        XCTAssertEqual(span.attributes[CrashReportKeys.screenName.rawValue], .string("Home"))
    }

    func testCrashSpanKeepsCrashedSessionId() throws {
        let provider = RecordingTracerProvider(stampedSessionId: "0123456789abcdef0123456789abcdef")

        _ = CrashReports()
            .send(
                crashReport: [.sessionId: "fedcba9876543210fedcba9876543210"],
                sharedState: MockAgentSharedState(),
                timestamp: Date(),
                tracerProvider: provider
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
                guard let customData = readCrashCustomData(in: crashReports) else {
                    return false
                }

                return customData[sessionIdKey] == sessionId
            },
            evaluatedWith: crashReports
        )
        wait(for: [cachedExpectation], timeout: 2)
    }
}

private func testUncaughtExceptionHandler(_: NSException) {}

@available(iOS 17.0, tvOS 17.0, macCatalyst 17.0, *)
private final class CrashCacheTestExecutor: SerialExecutor {

    // The SerialExecutor requirement consumes ExecutorJob. Its other overloads are deprecated.
    // swiftformat:disable:next noExplicitOwnership
    func enqueue(_ job: consuming ExecutorJob) {
        let unownedJob = UnownedJob(job)
        DispatchQueue.main.async {
            unownedJob.runSynchronously(on: self.asUnownedSerialExecutor())
        }
    }
}

@available(iOS 17.0, tvOS 17.0, macCatalyst 17.0, *)
private actor MainBackedCrashCacheProbe {

    private let executor = CrashCacheTestExecutor()

    nonisolated var unownedExecutor: UnownedSerialExecutor {
        executor.asUnownedSerialExecutor()
    }

    func refresh(_ cache: CrashCustomDataCache, reporter: CrashReporterHandle) -> (Bool, Data?) {
        let isMainThread = Thread.isMainThread
        cache.refreshSessionId()
        return (isMainThread, reporter.customData)
    }
}
