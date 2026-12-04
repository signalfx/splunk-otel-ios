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

    // MARK: - Reads of an expired session

    /// A read never changes session state: after the background timeout has passed, but before any
    /// lifecycle event or deadline call closes the session, reads leave it as it was.
    func testReadsOfAnExpiredSessionChangeNothing() throws {
        let center = NotificationCenter()
        let scheduler = ManualDeadlineScheduler()
        let fixture = makeFixture(activity: .active, notificationCenter: center, scheduler: scheduler)
        fixture.session.testSessionTimeout = 900
        fixture.session.activate()
        let resets = observeResets(of: fixture.session, in: center)
        defer { resets.stop() }

        var transitions: [SessionTransition] = []
        let transitionObserver = center.addObserver(
            forName: DefaultSession.sessionTransitionNotification,
            object: nil,
            queue: nil
        ) { notification in
            if let transition = notification.object as? SessionTransition {
                transitions.append(transition)
            }
        }
        defer { center.removeObserver(transitionObserver) }

        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        let backgroundDate = fixture.clock.now
        fixture.clock.advance(by: 901)
        let deadlinesBeforeReads = scheduler.pendingDeadlines
        let storedBeforeReads = fixture.model.sessions

        XCTAssertEqual(deadlinesBeforeReads, [backgroundDate.addingTimeInterval(900)])

        let item = try XCTUnwrap(fixture.session.currentSessionItem)
        let snapshot = try XCTUnwrap(fixture.session.currentSessionSnapshot)

        for _ in 0 ..< 2 {
            XCTAssertEqual(fixture.session.currentSessionId, "session-1")
            XCTAssertEqual(fixture.session.currentSessionItem, item)
            XCTAssertEqual(fixture.session.currentSessionStart, item.start)
            XCTAssertEqual(fixture.session.currentSessionLastActivity, snapshot.lastActivity)
            XCTAssertEqual(fixture.session.currentSessionSnapshot, snapshot)
            XCTAssertEqual(fixture.session.sessionId(for: fixture.clock.now), "session-1")
        }

        XCTAssertEqual(fixture.model.sessions, storedBeforeReads)
        XCTAssertEqual(fixture.model.sessions.map(\.id), ["session-1"])
        XCTAssertNil(fixture.model.sessions.first?.closed)
        XCTAssertNil(fixture.model.sessions.first?.end)
        XCTAssertTrue(resets.events.isEmpty)
        XCTAssertTrue(transitions.isEmpty)
        XCTAssertEqual(scheduler.pendingDeadlines, deadlinesBeforeReads)

        // The session ends when the app returns, not when it is read
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)

        XCTAssertNil(fixture.session.currentSessionId)
        XCTAssertEqual(fixture.model.sessions.first?.end, backgroundDate.addingTimeInterval(900))
    }
}
