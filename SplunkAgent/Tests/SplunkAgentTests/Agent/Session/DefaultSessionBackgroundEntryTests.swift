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

    // MARK: - Background entry before activation

    /// A background entry between the creation of the session manager and its activation is kept.
    ///
    /// An installation off the main thread can finish after the user has left the app. The session
    /// that compatibility mode creates at activation must still time out in the background.
    func testBackgroundEntryBeforeActivationTimeout() {
        let scheduler = ManualDeadlineScheduler()
        let fixture = makeFixture(
            activity: .unknown,
            allowBackgroundSessionCreation: true,
            scheduler: scheduler
        )
        fixture.session.testSessionTimeout = 900
        fixture.session.testMaxSessionLength = 14_400
        let backgroundEntry = fixture.clock.now

        fixture.session.applicationDidEnterBackground()
        fixture.clock.advance(by: 5)
        fixture.session.activate()

        XCTAssertEqual(fixture.session.currentSessionId, "session-1")
        XCTAssertEqual(scheduler.pendingDeadlines, [backgroundEntry.addingTimeInterval(900)])

        // A return after more than 15 minutes in the background rotates the session.
        fixture.clock.advance(by: 1_800)
        fixture.session.applicationWillEnterForeground()

        XCTAssertEqual(fixture.session.currentSessionId, "session-2")
    }

    /// In foreground-aware mode, a background entry before activation creates no session, and the next
    /// return to the foreground clears it.
    func testForegroundAwareEarlyBackgroundNoSession() throws {
        let scheduler = ManualDeadlineScheduler()
        let fixture = makeFixture(activity: .background, scheduler: scheduler)
        fixture.session.testSessionTimeout = 900
        fixture.session.testMaxSessionLength = 14_400

        fixture.session.applicationDidEnterBackground()
        fixture.session.activate()

        XCTAssertNil(fixture.session.currentSessionId)
        XCTAssertTrue(scheduler.pendingDeadlines.isEmpty)

        fixture.clock.advance(by: 1_800)
        fixture.activity.value = .active
        fixture.session.applicationWillEnterForeground()
        fixture.session.applicationDidBecomeActive()

        let start = try XCTUnwrap(fixture.session.currentSessionStart)
        XCTAssertEqual(fixture.session.currentSessionId, "session-1")
        XCTAssertEqual(scheduler.pendingDeadlines, [start.addingTimeInterval(14_400)])
    }


    // MARK: - Activation in the background

    /// Compatibility mode: a session created at an activation in the background gets the background
    /// timeout from activation, even when no background entry is posted.
    func testCompatActivationStartsBackgroundTimeout() {
        let scheduler = ManualDeadlineScheduler()
        let fixture = makeFixture(
            activity: .background,
            allowBackgroundSessionCreation: true,
            scheduler: scheduler
        )
        fixture.session.testSessionTimeout = 900
        fixture.session.testMaxSessionLength = 14_400
        let activation = fixture.clock.now

        fixture.session.activate()

        XCTAssertEqual(fixture.session.currentSessionId, "session-1")
        XCTAssertEqual(scheduler.pendingDeadlines, [activation.addingTimeInterval(900)])

        // The user opens the app hours later: the expired session is rotated.
        fixture.clock.advance(by: 9_000)
        fixture.activity.value = .inactive
        fixture.session.applicationWillEnterForeground()

        XCTAssertEqual(fixture.session.currentSessionId, "session-2")
    }

    /// Compatibility mode: a background entry that came before activation is kept.
    ///
    /// The background timeout counts from that entry, not from the later activation.
    func testCompatActivationKeepsEarlierEntry() {
        let scheduler = ManualDeadlineScheduler()
        let fixture = makeFixture(
            activity: .background,
            allowBackgroundSessionCreation: true,
            scheduler: scheduler
        )
        fixture.session.testSessionTimeout = 900
        fixture.session.testMaxSessionLength = 14_400
        let backgroundEntry = fixture.clock.now

        fixture.session.applicationDidEnterBackground()
        fixture.clock.advance(by: 5)
        fixture.session.activate()

        XCTAssertEqual(fixture.session.currentSessionId, "session-1")
        XCTAssertEqual(scheduler.pendingDeadlines, [backgroundEntry.addingTimeInterval(900)])
    }

    /// Compatibility mode: in scene and SwiftUI apps the state is `.background` during a foreground
    /// launch, so the foreground entry that follows keeps the session and clears the timeout.
    func testCompatForegroundKeepsBackgroundSession() throws {
        let scheduler = ManualDeadlineScheduler()
        let fixture = makeFixture(
            activity: .background,
            allowBackgroundSessionCreation: true,
            scheduler: scheduler
        )
        fixture.session.testSessionTimeout = 900
        fixture.session.testMaxSessionLength = 14_400
        fixture.session.activate()
        let start = try XCTUnwrap(fixture.session.currentSessionStart)

        fixture.clock.advance(by: 1)
        fixture.activity.value = .inactive
        fixture.session.applicationWillEnterForeground()
        fixture.activity.value = .active
        fixture.session.applicationDidBecomeActive()

        XCTAssertEqual(fixture.session.currentSessionId, "session-1")
        XCTAssertEqual(scheduler.pendingDeadlines, [start.addingTimeInterval(14_400)])
    }

    /// Compatibility mode: off the main thread the app state is unknown, so activation leaves the
    /// background timeout to the next background entry.
    func testCompatUnknownStateActivationNoTimeout() throws {
        let scheduler = ManualDeadlineScheduler()
        let fixture = makeFixture(
            activity: .unknown,
            allowBackgroundSessionCreation: true,
            scheduler: scheduler
        )
        fixture.session.testSessionTimeout = 900
        fixture.session.testMaxSessionLength = 14_400

        fixture.session.activate()

        let start = try XCTUnwrap(fixture.session.currentSessionStart)
        XCTAssertEqual(scheduler.pendingDeadlines, [start.addingTimeInterval(14_400)])
    }


    // MARK: - Background grace period

    /// Compatibility mode: repeated `didEnterBackground` posts must not push the grace period forward.
    ///
    /// `testRepeatedBackgroundNoExtraGrace` covers foreground-aware mode.
    func testCompatRepeatedBackgroundNoExtraGrace() {
        let fixture = makeFixture(activity: .active, allowBackgroundSessionCreation: true)
        fixture.session.testSessionTimeout = 900
        fixture.session.activate()

        fixture.session.applicationDidEnterBackground()
        fixture.clock.advance(by: 300)
        fixture.session.applicationDidEnterBackground()
        fixture.clock.advance(by: 300)
        fixture.session.applicationDidEnterBackground()

        fixture.clock.advance(by: 301)
        fixture.session.applicationWillEnterForeground()

        XCTAssertEqual(fixture.session.currentSessionId, "session-2")
    }
}
