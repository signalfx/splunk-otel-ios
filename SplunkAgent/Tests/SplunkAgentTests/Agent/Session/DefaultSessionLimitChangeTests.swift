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

    // MARK: - Session limit changes

    func testShorterMaxLengthMovesPendingDeadline() throws {
        let center = NotificationCenter()
        let scheduler = ManualDeadlineScheduler()
        let fixture = makeFixture(activity: .active, notificationCenter: center, scheduler: scheduler)
        fixture.session.testMaxSessionLength = 14_400
        fixture.session.activate()
        let start = try XCTUnwrap(fixture.session.currentSessionStart)

        fixture.session.testMaxSessionLength = 3_600
        center.post(name: ConfigurationHandler.sessionLimitsDidChangeNotification, object: nil)

        XCTAssertEqual(fixture.session.currentSessionId, "session-1")
        XCTAssertEqual(scheduler.pendingDeadlines, [start.addingTimeInterval(3_600)])
    }

    func testLimitChangeRotatesSessionPastNewLimit() {
        let center = NotificationCenter()
        let scheduler = ManualDeadlineScheduler()
        let fixture = makeFixture(activity: .active, notificationCenter: center, scheduler: scheduler)
        fixture.session.testMaxSessionLength = 14_400
        fixture.session.activate()

        fixture.clock.advance(by: 7_200)
        fixture.session.testMaxSessionLength = 3_600
        center.post(name: ConfigurationHandler.sessionLimitsDidChangeNotification, object: nil)

        XCTAssertEqual(fixture.session.currentSessionId, "session-2")
        XCTAssertEqual(fixture.model.sessions.first?.end, fixture.clock.now)
        XCTAssertEqual(scheduler.pendingDeadlines, [fixture.clock.now.addingTimeInterval(3_600)])
    }

    /// The configuration handler posts the change on the thread that fetched the configuration.
    func testOffMainLimitChangeAppliedOnMainQueue() throws {
        let center = NotificationCenter()
        let scheduler = ManualDeadlineScheduler()
        let fixture = makeFixture(activity: .active, notificationCenter: center, scheduler: scheduler)
        fixture.session.testMaxSessionLength = 14_400
        fixture.session.activate()
        let start = try XCTUnwrap(fixture.session.currentSessionStart)
        fixture.session.testMaxSessionLength = 3_600

        let posted = DispatchSemaphore(value: 0)
        DispatchQueue.global()
            .async {
                center.post(name: ConfigurationHandler.sessionLimitsDidChangeNotification, object: nil)
                posted.signal()
            }
        XCTAssertEqual(posted.wait(timeout: .now() + 5), .success)

        // The main thread waited, so it has not run its queue since the post.
        XCTAssertEqual(scheduler.pendingDeadlines, [start.addingTimeInterval(14_400)])

        // Enqueued after the session's own main-queue call.
        let applied = expectation(description: "main queue ran after the change")
        DispatchQueue.main.async {
            applied.fulfill()
        }

        wait(for: [applied], timeout: 5)

        XCTAssertEqual(scheduler.pendingDeadlines, [start.addingTimeInterval(3_600)])
    }
}
