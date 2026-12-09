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

/// A process suspended in the background past a session limit, then resumed.
///
/// On resume the main queue can run the past-due deadline call before or after UIKit posts
/// `willEnterForegroundNotification`, and a process can also resume in the background (a silent
/// push or a background fetch) with no foreground entry. Every order must give the same sessions
/// and post each notification once.
final class SessionResumeTests: XCTestCase {

    // MARK: - Foreground-aware mode

    func testForegroundAwareResumeDeadlineFirst() throws {
        let fixture = try SessionLifecycleFixture(activity: .active)
        fixture.session.activate()
        let backgroundDate = fixture.clock.now
        fixture.enterBackground()
        XCTAssertEqual(fixture.scheduler.pendingDeadlines, [backgroundDate.addingTimeInterval(900)])
        fixture.log.clear()

        fixture.clock.advance(by: 1_200)
        fixture.runDueDeadlines()
        fixture.enterForeground()
        fixture.becomeActive()

        XCTAssertEqual(fixture.log.entries, Self.expiryThenNextSession)
        XCTAssertEqual(fixture.model.sessions.first?.end, backgroundDate.addingTimeInterval(900))
        let start = try XCTUnwrap(fixture.session.currentSessionStart)
        XCTAssertEqual(fixture.scheduler.pendingDeadlines, [start.addingTimeInterval(14_400)])
    }

    func testForegroundAwareResumeForegroundFirst() throws {
        let fixture = try SessionLifecycleFixture(activity: .active)
        fixture.session.activate()
        let backgroundDate = fixture.clock.now
        fixture.enterBackground()
        fixture.log.clear()

        fixture.clock.advance(by: 1_200)
        fixture.enterForeground()
        XCTAssertNil(fixture.session.currentSessionId)
        XCTAssertTrue(fixture.scheduler.pendingDeadlines.isEmpty, "The foreground entry cancels the past-due call")
        fixture.runDueDeadlines()
        fixture.becomeActive()

        XCTAssertEqual(fixture.log.entries, Self.expiryThenNextSession)
        XCTAssertEqual(fixture.model.sessions.first?.end, backgroundDate.addingTimeInterval(900))
    }

    /// A silent push or a background fetch resumes the process after the grace period: the session
    /// ends at once, the background work has no session, and the next one starts when the user opens
    /// the app.
    func testForegroundAwareResumeInBackgroundEnds() throws {
        let fixture = try SessionLifecycleFixture(activity: .active)
        fixture.session.activate()
        let backgroundDate = fixture.clock.now
        fixture.enterBackground()
        fixture.log.clear()

        fixture.clock.advance(by: 1_200)
        fixture.runDueDeadlines()

        XCTAssertNil(fixture.session.currentSessionId)
        XCTAssertEqual(
            fixture.log.entries,
            ["will:session-1 current:session-1", "ended:session-1", "did:nil previous:session-1 current:nil"]
        )
        XCTAssertTrue(fixture.scheduler.pendingDeadlines.isEmpty)

        fixture.clock.advance(by: 3_600)
        fixture.runDueDeadlines()
        fixture.enterForeground()
        fixture.becomeActive()

        XCTAssertEqual(fixture.log.entries, Self.expiryThenNextSession)
        XCTAssertEqual(fixture.model.sessions.first?.end, backgroundDate.addingTimeInterval(900))
    }

    /// The 4-hour limit passes during a short background stay while the process is suspended.
    ///
    /// The session ends at the limit with no replacement, and the next one is not linked to it.
    func testForegroundAwareSuspendedPastMaxEnds() throws {
        let fixture = try SessionLifecycleFixture(activity: .active)
        fixture.session.activate()
        let start = try XCTUnwrap(fixture.session.currentSessionStart)
        fixture.clock.advance(by: 14_100)
        fixture.enterBackground()
        XCTAssertEqual(fixture.scheduler.pendingDeadlines, [start.addingTimeInterval(14_400)])
        fixture.log.clear()

        fixture.clock.advance(by: 600)
        fixture.runDueDeadlines()
        fixture.enterForeground()
        fixture.becomeActive()

        XCTAssertEqual(fixture.log.entries, Self.expiryThenNextSession)
        XCTAssertEqual(fixture.model.sessions.first?.end, start.addingTimeInterval(14_400))
    }


    // MARK: - Compatibility mode

    func testCompatResumeRotatesOnceEitherOrder() throws {
        for deadlineCallFirst in [true, false] {
            let fixture = try SessionLifecycleFixture(activity: .active, allowBackgroundSessionCreation: true)
            fixture.session.activate()
            fixture.enterBackground()
            fixture.log.clear()

            fixture.clock.advance(by: 1_200)

            if deadlineCallFirst {
                fixture.runDueDeadlines()
                fixture.enterForeground()
            }
            else {
                fixture.enterForeground()
                fixture.runDueDeadlines()
            }

            fixture.becomeActive()

            XCTAssertEqual(
                fixture.log.entries,
                [
                    "will:session-1 current:session-1",
                    "rotated:nil->session-2",
                    "held:session-2 previous:-",
                    "did:session-2 current:session-2"
                ],
                "deadline call first: \(deadlineCallFirst)"
            )

            // The replacement is the foreground session: only its maximum-length deadline remains.
            let start = try XCTUnwrap(fixture.session.currentSessionStart)
            XCTAssertEqual(
                fixture.scheduler.pendingDeadlines,
                [start.addingTimeInterval(14_400)],
                "deadline call first: \(deadlineCallFirst)"
            )
        }
    }


    // MARK: - Expected logs

    /// The end of session 1 with no replacement, then the creation of session 2.
    private static let expiryThenNextSession = [
        "will:session-1 current:session-1",
        "ended:session-1",
        "did:nil previous:session-1 current:nil",
        "created:session-2",
        "held:session-2 previous:-",
        "did:session-2 current:session-2"
    ]
}
