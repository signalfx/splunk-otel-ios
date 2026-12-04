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

/// Which app state changes start, keep or restart the 15-minute background grace period.
///
/// Some tests here pin today's behavior for cases where the intended behavior is undecided or
/// differs from it; their comments say so.
final class SessionBackgroundIntervalTests: XCTestCase {

    // MARK: - Inactive without background

    /// An inactive period without a background entry keeps the session.
    ///
    /// Control Center, Notification Center or a call screen makes the app inactive without a
    /// background entry. However long that lasts, no grace period runs.
    func testLongInactiveKeepsSessionBothModes() throws {
        for allowBackgroundSessionCreation in [false, true] {
            let fixture = try SessionLifecycleFixture(
                activity: .active,
                allowBackgroundSessionCreation: allowBackgroundSessionCreation
            )
            fixture.session.activate()
            let start = try XCTUnwrap(fixture.session.currentSessionStart)
            fixture.log.clear()

            fixture.resignActive()
            fixture.clock.advance(by: 1_200)
            fixture.runDueDeadlines()
            fixture.becomeActive()

            let mode = "compatibility mode: \(allowBackgroundSessionCreation)"
            XCTAssertEqual(fixture.session.currentSessionId, "session-1", mode)
            XCTAssertTrue(fixture.log.entries.isEmpty, mode)
            XCTAssertEqual(fixture.scheduler.pendingDeadlines, [start.addingTimeInterval(14_400)], mode)
        }
    }


    // MARK: - Foreground entry without activation

    /// Pins today's behavior: a background interval ends at `willEnterForegroundNotification`, even
    /// if the app never becomes active, so the next `didEnterBackgroundNotification` starts a new
    /// 15-minute grace period.
    func testForegroundEntryNewBackgroundInterval() throws {
        let fixture = try SessionLifecycleFixture(activity: .active)
        fixture.session.activate()
        let firstBackground = fixture.clock.now
        fixture.enterBackground()

        fixture.clock.advance(by: 600)
        fixture.enterForeground()
        fixture.enterBackground()

        XCTAssertEqual(fixture.scheduler.pendingDeadlines, [firstBackground.addingTimeInterval(1_500)])

        fixture.clock.advance(by: 600)
        fixture.runDueDeadlines()

        XCTAssertEqual(fixture.session.currentSessionId, "session-1", "20 minutes after the first background entry")
    }


    // MARK: - Before activation

    /// An early activation followed by a background entry creates no session.
    ///
    /// The app becomes active and then goes to the background while an off-main installation is
    /// still running. The early activation must not create a background-only session.
    func testActivationAfterActiveBackgroundNoSession() throws {
        let fixture = try SessionLifecycleFixture(activity: .inactive)

        fixture.becomeActive()
        fixture.enterBackground()
        fixture.session.activate()

        XCTAssertNil(fixture.session.currentSessionId)
        XCTAssertTrue(fixture.log.entries.isEmpty)

        fixture.enterForeground()
        fixture.becomeActive()

        XCTAssertEqual(
            fixture.log.entries,
            ["held:session-1 previous:-", "did:session-1 current:session-1", "created:session-1"]
        )
    }


    // MARK: - Compatibility mode session created in the background

    /// A compatibility-mode session created in the background starts its grace period at once.
    ///
    /// UIKit posts no `didEnterBackgroundNotification` for a process that starts in the background.
    /// The 15-minute grace period starts at activation, or at a `didEnterBackgroundNotification`
    /// that arrives between `DefaultSession.init` and `activate()`. A session that stays in the
    /// background longer is rotated before the user opens the app.
    func testCompatBackgroundCreatedStartsGrace() throws {
        for backgroundEntryBeforeActivation in [false, true] {
            let route = "background entry before activation: \(backgroundEntryBeforeActivation)"
            let fixture = try SessionLifecycleFixture(
                activity: backgroundEntryBeforeActivation ? .active : .background,
                allowBackgroundSessionCreation: true
            )

            if backgroundEntryBeforeActivation {
                fixture.enterBackground()
            }

            fixture.session.activate()
            let start = try XCTUnwrap(fixture.session.currentSessionStart, route)
            XCTAssertEqual(fixture.scheduler.pendingDeadlines, [start.addingTimeInterval(900)], route)
            fixture.log.clear()

            fixture.clock.advance(by: 7_200)
            fixture.runDueDeadlines()

            // The grace period ended in the background, so the session was rotated there, without
            // a link to the expired session, before the user opens the app.
            XCTAssertEqual(fixture.session.currentSessionId, "session-2", route)
            XCTAssertEqual(
                fixture.log.entries,
                [
                    "will:session-1 current:session-1",
                    "held:session-2 previous:-",
                    "did:session-2 current:session-2",
                    "rotated:nil->session-2"
                ],
                route
            )
            let rotation = try XCTUnwrap(fixture.session.currentSessionStart, route)
            XCTAssertEqual(rotation, start.addingTimeInterval(7_200), route)
            fixture.log.clear()

            fixture.enterForeground()
            fixture.becomeActive()

            XCTAssertEqual(fixture.session.currentSessionId, "session-2", route)
            XCTAssertTrue(fixture.log.entries.isEmpty, route)
            XCTAssertEqual(fixture.scheduler.pendingDeadlines, [rotation.addingTimeInterval(14_400)], route)
        }
    }


    // MARK: - During installation

    /// Builds a compatibility-mode session whose installation has not yet called `startRefreshing()`.
    ///
    /// The first session's did-reset is already posted, and the log is empty.
    private func makeInstallingFixture() throws -> SessionLifecycleFixture {
        let fixture = try SessionLifecycleFixture(activity: .active, allowBackgroundSessionCreation: true)
        fixture.session.activate(waitsForInstall: true)
        fixture.session.releaseInitialSessionNotification()
        fixture.log.clear()

        return fixture
    }

    /// A foreground entry during installation ends the background interval at once.
    ///
    /// The user leaves the app for 10 minutes while an installation off the main thread runs, then
    /// comes back. The installation ends 10 minutes later. Only the 10 minutes in the background count
    /// toward the 15-minute timeout.
    func testForegroundEntryDuringInstallEndsInterval() throws {
        let fixture = try makeInstallingFixture()
        let start = try XCTUnwrap(fixture.session.currentSessionStart)

        fixture.enterBackground()
        fixture.clock.advance(by: 600)
        fixture.enterForeground()
        fixture.becomeActive()
        fixture.clock.advance(by: 600)
        fixture.session.startRefreshing()

        XCTAssertEqual(fixture.session.currentSessionId, "session-1")
        XCTAssertTrue(fixture.log.entries.isEmpty)
        XCTAssertEqual(fixture.scheduler.pendingDeadlines, [start.addingTimeInterval(14_400)])
    }

    /// A second background entry during installation starts a new interval.
    ///
    /// The timeout counts from the second background entry, not from the first one.
    func testSecondBackgroundEntryDuringInstallStartsInterval() throws {
        let fixture = try makeInstallingFixture()

        fixture.enterBackground()
        fixture.clock.advance(by: 600)
        fixture.enterForeground()
        fixture.becomeActive()
        fixture.clock.advance(by: 600)
        let secondBackground = fixture.clock.now
        fixture.enterBackground()
        fixture.clock.advance(by: 600)
        fixture.session.startRefreshing()

        XCTAssertEqual(fixture.session.currentSessionId, "session-1")
        XCTAssertTrue(fixture.log.entries.isEmpty)
        XCTAssertEqual(fixture.scheduler.pendingDeadlines, [secondBackground.addingTimeInterval(900)])
    }

    /// A background stay during installation that passed the timeout still rotates the session once.
    ///
    /// The foreground entry keeps the expired interval for `startRefreshing()`, also when the app has
    /// gone to the background again by then.
    func testExpiredStayDuringInstallRotatesOnce() throws {
        for backgroundAgain in [false, true] {
            let route = "in the background again: \(backgroundAgain)"
            let fixture = try makeInstallingFixture()

            fixture.enterBackground()
            fixture.clock.advance(by: 1_000)
            fixture.enterForeground()
            fixture.becomeActive()

            if backgroundAgain {
                fixture.clock.advance(by: 60)
                fixture.enterBackground()
            }

            fixture.clock.advance(by: 60)
            fixture.session.startRefreshing()

            XCTAssertEqual(fixture.session.currentSessionId, "session-2", route)
            XCTAssertEqual(
                fixture.log.entries,
                [
                    "will:session-1 current:session-1",
                    "held:session-2 previous:-",
                    "did:session-2 current:session-2",
                    "rotated:nil->session-2"
                ],
                route
            )
        }
    }
}
