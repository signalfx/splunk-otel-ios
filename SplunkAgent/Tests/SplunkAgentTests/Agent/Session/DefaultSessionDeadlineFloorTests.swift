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

    // MARK: - Shortest interval between deadline calls

    /// A maximum length of zero must not rotate the session on every main-queue turn.
    func testZeroMaxLengthRotatesOncePerSecond() throws {
        let scheduler = ManualDeadlineScheduler()
        let fixture = makeFixture(activity: .active, scheduler: scheduler)
        fixture.session.testMaxSessionLength = 0
        fixture.session.activate()
        let firstStart = try XCTUnwrap(fixture.session.currentSessionStart)

        // Eight main-queue turns over two seconds. The first call runs on the first turn.
        for _ in 0 ..< 8 {
            fixture.clock.advance(by: 0.25)
            scheduler.runDue(at: fixture.clock.now)
        }

        XCTAssertEqual(fixture.model.sessions.map(\.id), ["session-1", "session-2", "session-3"])
        XCTAssertEqual(
            fixture.model.sessions.map(\.start),
            [firstStart, firstStart.addingTimeInterval(0.25), firstStart.addingTimeInterval(1.25)]
        )
    }

    /// Only a deadline call that follows another one waits the minimum interval.
    ///
    /// The first call is scheduled at the deadline, even one that has passed. After a call has run,
    /// the next one waits at least ``DefaultSession/minimumDeadlineCallInterval``.
    func testRepeatedDeadlineCallWaitsOneSecond() throws {
        for limit in [0, -14_400, 0.001] {
            let scheduler = ManualDeadlineScheduler()
            let fixture = makeFixture(activity: .active, scheduler: scheduler)
            fixture.session.testMaxSessionLength = limit
            fixture.session.activate()
            let start = try XCTUnwrap(fixture.session.currentSessionStart)

            XCTAssertEqual(
                scheduler.pendingDeadlines,
                [start.addingTimeInterval(limit)],
                "maximum length \(limit), first call"
            )

            fixture.clock.advance(by: 0.25)
            scheduler.runDue(at: fixture.clock.now)

            XCTAssertEqual(
                scheduler.pendingDeadlines,
                [fixture.clock.now.addingTimeInterval(DefaultSession.minimumDeadlineCallInterval)],
                "maximum length \(limit), next call"
            )
        }
    }

    /// A reschedule that is not a repeated deadline call keeps a deadline that has passed, so the
    /// rotation still runs on the next main-queue turn.
    func testBackgroundEntryAfterOverdueKeepsDeadline() throws {
        let scheduler = ManualDeadlineScheduler()
        let fixture = makeFixture(activity: .active, scheduler: scheduler)
        fixture.session.testSessionTimeout = 900
        fixture.session.testMaxSessionLength = 14_400
        fixture.session.activate()
        let deadline = try XCTUnwrap(fixture.session.currentSessionStart).addingTimeInterval(14_400)

        // The deadline passes while the main queue is busy, and the app enters the background before
        // the deadline call runs.
        fixture.clock.advance(by: 14_400.5)
        fixture.session.applicationDidEnterBackground()

        XCTAssertEqual(scheduler.pendingDeadlines, [deadline])
    }

    /// A clock set back after a deadline call must not hold the next call until the old time.
    ///
    /// The floor counts from the earlier of the last run and now, so the background timeout still
    /// ends the session 15 minutes after the background entry.
    func testClockSetBackDoesNotDelayNextDeadline() {
        let scheduler = ManualDeadlineScheduler()
        let fixture = makeFixture(activity: .active, scheduler: scheduler)
        fixture.session.testSessionTimeout = 900
        fixture.session.testMaxSessionLength = 14_400
        fixture.session.activate()

        // A rotation at the maximum length records when the deadline call ran.
        fixture.clock.advance(by: 14_401)
        scheduler.runDue(at: fixture.clock.now)
        XCTAssertEqual(fixture.session.currentSessionId, "session-2")

        // The clock is set back an hour, then the app enters the background.
        fixture.clock.advance(by: -3_600)
        fixture.session.applicationDidEnterBackground()
        let backgroundEntry = fixture.clock.now

        XCTAssertEqual(scheduler.pendingDeadlines, [backgroundEntry.addingTimeInterval(900)])

        fixture.clock.advance(by: 901)
        scheduler.runDue(at: fixture.clock.now)

        XCTAssertNil(fixture.session.currentSessionId)
        // The end would be earlier than the start of this session, because the clock moved back, so it is
        // not stored (see `SessionItem.close(at:)`).
        XCTAssertEqual(fixture.model.sessions.last?.id, "session-2")
        XCTAssertEqual(fixture.model.sessions.last?.closed, true)
        XCTAssertNil(fixture.model.sessions.last?.end)
    }
}
