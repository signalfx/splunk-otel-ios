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

/// The held `session.start` event, the reset notifications and the internal transition, in the order
/// one session change produces them.
///
/// `session.previous_id` is set only on a 4-hour rotation. Will-reset comes before a rotation or an
/// end. Did-reset follows every session change, including the first one. Its previous ID is the
/// ended session's ID, or for a rotation the new `session.start` event's `session.previous_id`.
/// Neither notification is posted at termination.
final class SessionNotificationOrderTests: XCTestCase {

    // MARK: - First session

    func testFirstSessionActivationEventOrder() throws {
        let fixture = try SessionLifecycleFixture(activity: .background)
        fixture.session.activate()
        fixture.enterForeground(reading: .inactive)

        XCTAssertTrue(fixture.log.entries.isEmpty)

        fixture.becomeActive()

        XCTAssertEqual(
            fixture.log.entries,
            ["created:session-1", "held:session-1 previous:-", "did:session-1 current:session-1"]
        )
    }

    func testCompatInstallHoldsStartResetCreated() throws {
        let fixture = try SessionLifecycleFixture(activity: .background, allowBackgroundSessionCreation: true)

        fixture.session.activate()

        XCTAssertEqual(
            fixture.log.entries,
            ["created:session-1", "held:session-1 previous:-", "did:session-1 current:session-1"]
        )
    }


    // MARK: - First session held until installation has set the shared agent

    func testCompatFirstAnnouncedAfterHeldNotifs() throws {
        let fixture = try SessionLifecycleFixture(activity: .background, allowBackgroundSessionCreation: true)

        fixture.session.activate(waitsForInstall: true)

        XCTAssertTrue(fixture.log.entries.isEmpty)
        XCTAssertEqual(fixture.heldStartEntries(), ["held:session-1 previous:-"])

        fixture.session.releaseInitialSessionNotification()
        fixture.session.startRefreshing()

        XCTAssertEqual(
            fixture.log.entries,
            ["created:session-1", "held:session-1 previous:-", "did:session-1 current:session-1"]
        )
    }

    /// In foreground-aware mode, the session of an installation on an active app is created when refreshes
    /// start, after the release, so its notifications are posted at once.
    func testForegroundAwareInstallHoldsNotifs() throws {
        let fixture = try SessionLifecycleFixture(activity: .active)

        fixture.session.activate(waitsForInstall: true)

        XCTAssertTrue(fixture.log.entries.isEmpty)
        XCTAssertEqual(fixture.heldStartEntries(), [], "The session is created when refreshes start.")

        fixture.session.releaseInitialSessionNotification()
        fixture.session.startRefreshing()

        XCTAssertEqual(
            fixture.log.entries,
            ["created:session-1", "held:session-1 previous:-", "did:session-1 current:session-1"]
        )
    }

    func testReleaseFromOtherThreadPostsOnMain() throws {
        let fixture = try SessionLifecycleFixture(activity: .background, allowBackgroundSessionCreation: true)
        fixture.session.activate(waitsForInstall: true)

        let didReset = expectation(
            forNotification: DefaultSession.sessionDidResetNotification,
            object: nil,
            notificationCenter: fixture.center
        ) { _ in
            XCTAssertTrue(Thread.isMainThread)
            return true
        }

        // Block the main thread, so the main queue cannot run the release before the check below.
        let released = DispatchSemaphore(value: 0)
        DispatchQueue.global()
            .async {
                fixture.session.releaseInitialSessionNotification()
                fixture.session.startRefreshing()
                released.signal()
            }
        guard released.wait(timeout: .now() + 2) == .success else {
            XCTFail("Release blocked the worker until the main queue ran")
            return
        }

        // The release itself runs on the main queue, so nothing has been posted yet.
        XCTAssertTrue(fixture.log.entries.isEmpty)
        XCTAssertEqual(fixture.heldStartEntries(), ["held:session-1 previous:-"])

        let drained = expectation(description: "main queue turn")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained, didReset], timeout: 2)

        XCTAssertEqual(
            fixture.log.entries,
            ["created:session-1", "held:session-1 previous:-", "did:session-1 current:session-1"]
        )
    }

    func testRotationBeforeReleaseAnnouncesHeldOnce() throws {
        let fixture = try SessionLifecycleFixture(activity: .background, allowBackgroundSessionCreation: true)
        fixture.session.activate(waitsForInstall: true)

        fixture.session.rotateSession(previousSessionId: "session-1")
        fixture.session.releaseInitialSessionNotification()
        fixture.session.startRefreshing()

        XCTAssertEqual(
            fixture.log.entries,
            [
                "created:session-1",
                "held:session-1 previous:-",
                "did:session-1 current:session-1",
                "will:session-1 current:session-1",
                "rotated:session-1->session-2",
                "held:session-2 previous:session-1",
                "did:session-2 previous:session-1 current:session-2"
            ]
        )
    }

    /// Compatibility mode: activation creates the session and holds its notifications; an end posts them first.
    func testEndBeforeReleaseAnnouncesHeldFirst() throws {
        let fixture = try SessionLifecycleFixture(activity: .active, allowBackgroundSessionCreation: true)
        fixture.session.activate(waitsForInstall: true)

        fixture.session.endSession()
        fixture.session.releaseInitialSessionNotification()
        fixture.session.startRefreshing()

        // The end drains the held creation before its own notifications, and the release has
        // nothing left to post.
        XCTAssertEqual(
            fixture.log.entries,
            [
                "created:session-1",
                "held:session-1 previous:-",
                "did:session-1 current:session-1",
                "ended:session-1",
                "did:nil previous:session-1 current:nil"
            ]
        )
    }

    func testSessionCreatedAfterReleaseAnnouncedOnce() throws {
        let fixture = try SessionLifecycleFixture(activity: .active)
        fixture.session.activate(waitsForInstall: true)
        fixture.session.releaseInitialSessionNotification()
        fixture.session.startRefreshing()
        fixture.session.endSession()
        fixture.log.clear()

        fixture.becomeActive()

        XCTAssertEqual(
            fixture.log.entries,
            ["created:session-2", "held:session-2 previous:-", "did:session-2 current:session-2"]
        )
    }


    // MARK: - Rotation

    func testForegroundMaxRotationLinksBothModes() throws {
        for allowBackgroundSessionCreation in [false, true] {
            let fixture = try SessionLifecycleFixture(
                activity: .active,
                allowBackgroundSessionCreation: allowBackgroundSessionCreation
            )
            fixture.session.activate()
            fixture.log.clear()

            fixture.clock.advance(by: 14_401)
            fixture.runDueDeadlines()

            XCTAssertEqual(
                fixture.log.entries,
                [
                    "will:session-1 current:session-1",
                    "rotated:session-1->session-2",
                    "held:session-2 previous:session-1",
                    "did:session-2 previous:session-1 current:session-2"
                ],
                "compatibility mode: \(allowBackgroundSessionCreation)"
            )
        }
    }

    func testCompatTimeoutRotationNotLinked() throws {
        let fixture = try SessionLifecycleFixture(activity: .active, allowBackgroundSessionCreation: true)
        fixture.session.activate()
        fixture.enterBackground()
        fixture.log.clear()

        fixture.clock.advance(by: 901)
        fixture.runDueDeadlines()

        // The start event, the did-reset and the transition all have no previous session.
        XCTAssertEqual(
            fixture.log.entries,
            [
                "will:session-1 current:session-1",
                "rotated:nil->session-2",
                "held:session-2 previous:-",
                "did:session-2 current:session-2"
            ]
        )
    }


    // MARK: - Expiry

    func testBackgroundTimeoutPostsWillEndedThenDid() throws {
        let fixture = try SessionLifecycleFixture(activity: .active)
        fixture.session.activate()
        fixture.enterBackground()
        fixture.log.clear()

        fixture.clock.advance(by: 901)
        fixture.runDueDeadlines()

        XCTAssertEqual(
            fixture.log.entries,
            ["will:session-1 current:session-1", "ended:session-1", "did:nil previous:session-1 current:nil"]
        )

        fixture.enterForeground()
        fixture.becomeActive()

        XCTAssertEqual(
            fixture.log.entries,
            [
                "will:session-1 current:session-1",
                "ended:session-1",
                "did:nil previous:session-1 current:nil",
                "created:session-2",
                "held:session-2 previous:-",
                "did:session-2 current:session-2"
            ]
        )
    }


    // MARK: - Termination

    func testTerminationPostsNothingBothModes() throws {
        for allowBackgroundSessionCreation in [false, true] {
            let fixture = try SessionLifecycleFixture(
                activity: .active,
                allowBackgroundSessionCreation: allowBackgroundSessionCreation
            )
            fixture.session.activate()
            fixture.enterBackground()
            fixture.log.clear()

            fixture.clock.advance(by: 30)
            fixture.terminate()

            let mode = "compatibility mode: \(allowBackgroundSessionCreation)"
            XCTAssertTrue(fixture.log.entries.isEmpty, mode)
            XCTAssertEqual(fixture.session.currentSessionId, "session-1", mode)
            XCTAssertEqual(fixture.model.sessions.first?.end, fixture.clock.now, mode)
            XCTAssertTrue(fixture.scheduler.pendingDeadlines.isEmpty, mode)
        }
    }
}
