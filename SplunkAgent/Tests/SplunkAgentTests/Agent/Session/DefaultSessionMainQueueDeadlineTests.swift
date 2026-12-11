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

import XCTest

@testable import SplunkAgent

extension DefaultSessionTests {

    // MARK: - Main-queue deadline calls

    /// `asyncAfter` would let a call hours away run up to 60 seconds late, past the attribution
    /// tolerance, so the default scheduler requests a timer with a small leeway.
    func testDefaultSchedulerRequestsASmallLeeway() throws {
        let scheduled = DefaultSession.scheduleOnMainQueue(at: Date().addingTimeInterval(14_400)) {}
        defer { scheduled?.cancel() }

        // Accepted limit: this reads the stored property; a timer-factory seam is not worth adding.
        let call = try XCTUnwrap(scheduled as? MainQueueDeadlineCall)
        XCTAssertEqual(call.leeway, .milliseconds(100))
    }

    func testMainQueueDeadlineRunsOnMainThread() {
        let ran = expectation(description: "deadline call ran")
        var ranOnMainThread: Bool?
        let call = DefaultSession.scheduleOnMainQueue(at: Date().addingTimeInterval(0.05)) {
            ranOnMainThread = Thread.isMainThread
            ran.fulfill()
        }

        wait(for: [ran], timeout: 5)
        call?.cancel()

        XCTAssertEqual(ranOnMainThread, true)
    }

    func testDeadlineRotatesAfterRefreshingStartsOffMain() {
        let center = NotificationCenter()
        let session = DefaultSession(
            sessionsModel: SessionsModel(storage: UserDefaultsStorageTestBuilder.buildCleanStorage(named: UUID().uuidString)),
            notificationCenter: center
        )
        session.testMaxSessionLength = 1

        let firstId = session.currentSessionId
        let rotated = expectation(
            forNotification: DefaultSession.sessionWillResetNotification,
            object: nil,
            notificationCenter: center
        ) { notification in
            XCTAssertTrue(Thread.isMainThread)
            return notification.object as? String == firstId
        }
        let started = expectation(description: "Started refresh without a run loop")
        DispatchQueue.global()
            .async {
                session.startRefreshing()
                started.fulfill()
            }

        wait(for: [started, rotated], timeout: 5)
        XCTAssertNotEqual(session.currentSessionId, firstId)
    }

    func testRemoteLimitChangeWaitsForRefreshing() {
        let center = NotificationCenter()
        let session = DefaultSession(
            sessionsModel: SessionsModel(storage: UserDefaultsStorageTestBuilder.buildCleanStorage(named: UUID().uuidString)),
            notificationCenter: center,
            applicationActivity: { .active },
            scheduleDeadline: { _, _ in nil }
        )
        let firstSession = session.currentSessionItem
        session.testMaxSessionLength = .leastNonzeroMagnitude
        XCTAssertGreaterThan(Date(), firstSession.start)

        center.post(name: ConfigurationHandler.sessionLimitsDidChangeNotification, object: nil)

        XCTAssertEqual(session.currentSessionId, firstSession.id)

        session.releaseInitialSessionNotification()
        session.startRefreshing()

        XCTAssertNotEqual(session.currentSessionId, firstSession.id)
    }

    func testCancelledMainQueueDeadlineNotRun() {
        let ran = expectation(description: "deadline call ran")
        ran.isInverted = true
        let call = DefaultSession.scheduleOnMainQueue(at: Date().addingTimeInterval(0.05)) {
            ran.fulfill()
        }

        call?.cancel()

        withExtendedLifetime(call) {
            wait(for: [ran], timeout: 0.5)
        }
    }

    /// A call that its owner releases without cancelling must not run later.
    func testReleasedMainQueueDeadlineNotRun() {
        let ran = expectation(description: "deadline call ran")
        ran.isInverted = true
        var call = DefaultSession.scheduleOnMainQueue(at: Date().addingTimeInterval(0.05)) {
            ran.fulfill()
        }
        XCTAssertNotNil(call)

        call = nil

        wait(for: [ran], timeout: 0.5)
    }
}
