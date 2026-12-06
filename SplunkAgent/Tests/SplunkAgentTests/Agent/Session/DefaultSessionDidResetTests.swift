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

/// The did-reset notification at each session change: what it carries, its thread and its order.
///
/// The tests run on the main thread and call the session directly. `SessionResetRecorder` keeps
/// only the posts that name the test's own sessions.
extension DefaultSessionTests {

    // MARK: - First session

    func testInitialSessionIsAnnouncedOnceWhenReleased() throws {
        let session = DefaultSessionTestBuilder.buildCompatibility(named: "initialDidResetTest", waitsForInstall: true)
        let recorder = SessionResetRecorder()
        let initialId = try XCTUnwrap(session.currentSessionId)

        XCTAssertEqual(recorder.posts(naming: [initialId]), [], "The notification waits for the release.")

        session.releaseInitialSessionNotification()
        session.releaseInitialSessionNotification()

        XCTAssertEqual(recorder.posts(naming: [initialId]), [.didReset(initialId)])
    }

    func testTerminationDropsHeldInitialSession() throws {
        let session = DefaultSessionTestBuilder.buildCompatibility(named: "terminationDidResetTest", waitsForInstall: true)
        let recorder = SessionResetRecorder()
        let initialId = try XCTUnwrap(session.currentSessionId)

        session.applicationWillTerminate()
        session.releaseInitialSessionNotification()

        XCTAssertEqual(recorder.posts(naming: [initialId]), [], "Nothing is posted at termination.")
    }


    // MARK: - Rotations

    func testMaximumLengthRotationCarriesPreviousId() throws {
        let session = DefaultSessionTestBuilder.buildCompatibility(named: "maxLengthDidResetTest")
        let recorder = SessionResetRecorder()
        let previousId = try XCTUnwrap(session.currentSessionId)

        // Any session is now longer than the limit. No run loop turn passes before it is restored.
        session.testMaxSessionLength = 0
        session.refreshSession()
        session.testMaxSessionLength = nil

        let newId = try XCTUnwrap(session.currentSessionId)
        XCTAssertEqual(
            recorder.posts(naming: [previousId, newId]),
            [.willReset(previousId), .didReset(newId, previous: previousId)]
        )
    }

    func testBackgroundTimeoutRotationHasNoPreviousId() throws {
        let session = DefaultSessionTestBuilder.buildCompatibility(named: "backgroundTimeoutDidResetTest")
        let recorder = SessionResetRecorder()
        let previousId = try XCTUnwrap(session.currentSessionId)

        session.testSessionTimeout = 0
        session.enterBackground = Date().addingTimeInterval(-1)
        session.refreshSession()
        session.testSessionTimeout = nil

        let newId = try XCTUnwrap(session.currentSessionId)
        XCTAssertNotEqual(newId, previousId)
        XCTAssertEqual(recorder.posts(naming: [previousId, newId]), [.willReset(previousId), .didReset(newId)])
    }


    // MARK: - Order

    /// A rotation before the release posts the held first session first.
    ///
    /// A session that `install` starts cannot rotate before the release, as it starts refreshing after it.
    /// This order is the fallback for a session that `install` does not start.
    func testRotationPostsHeldInitialSessionFirst() throws {
        let session = DefaultSessionTestBuilder.buildCompatibility(named: "heldBeforeRotationDidResetTest", waitsForInstall: true)
        let recorder = SessionResetRecorder()
        let initialId = try XCTUnwrap(session.currentSessionId)

        session.rotateSession(previousSessionId: initialId)
        let newId = try XCTUnwrap(session.currentSessionId)

        // The release that follows has nothing left to post
        session.releaseInitialSessionNotification()

        XCTAssertEqual(
            recorder.posts(naming: [initialId, newId]),
            [.didReset(initialId), .willReset(initialId), .didReset(newId, previous: initialId)]
        )
    }

    /// A rotation on the main thread posts the first session first, while a release from another thread waits.
    ///
    /// An installation off the main thread releases the first session to the main queue. A rotation
    /// on the main thread that comes before the main queue runs the release posts it first.
    func testOffMainReleaseStaysBeforeMainRotation() throws {
        let session = DefaultSessionTestBuilder.buildCompatibility(named: "offMainReleaseDidResetTest", waitsForInstall: true)
        let recorder = SessionResetRecorder()
        let initialId = try XCTUnwrap(session.currentSessionId)

        runOffMainThread {
            session.releaseInitialSessionNotification()
        }
        XCTAssertEqual(recorder.posts(naming: [initialId]), [], "The release waits for the main queue.")

        session.rotateSession(previousSessionId: initialId)
        let newId = try XCTUnwrap(session.currentSessionId)
        drainMainQueue()

        XCTAssertEqual(
            recorder.posts(naming: [initialId, newId]),
            [.didReset(initialId), .willReset(initialId), .didReset(newId, previous: initialId)]
        )
    }

    /// A rotation on the main thread posts after an earlier rotation from another thread.
    ///
    /// A rotation off the main thread posts its did-reset on the main queue. A rotation on the main
    /// thread that comes before the main queue runs it posts after it, so observers see the changes in order.
    func testOffMainRotationStaysBeforeMainRotation() throws {
        let session = DefaultSessionTestBuilder.buildCompatibility(named: "offMainRotationDidResetTest")
        let recorder = SessionResetRecorder()
        let firstId = try XCTUnwrap(session.currentSessionId)

        runOffMainThread {
            session.rotateSession(previousSessionId: firstId)
        }
        let secondId = try XCTUnwrap(session.currentSessionId)
        XCTAssertEqual(
            recorder.posts(naming: [firstId, secondId]),
            [.willReset(firstId, isMainThread: false)],
            "The will-reset is posted on the rotating thread; the did-reset waits for the main queue."
        )

        session.rotateSession(previousSessionId: secondId)
        let thirdId = try XCTUnwrap(session.currentSessionId)
        drainMainQueue()

        XCTAssertEqual(
            recorder.posts(naming: [firstId, secondId, thirdId]),
            [
                .willReset(firstId, isMainThread: false),
                .didReset(secondId, previous: firstId),
                .willReset(secondId),
                .didReset(thirdId, previous: secondId)
            ]
        )
    }


    /// An observer that rotates the session while the first session is announced sees the rotation after it.
    ///
    /// An observer that the center calls after it also gets the first session's did-reset before the rotation's.
    func testRotationFromDidResetObserverStaysInOrder() throws {
        let session = DefaultSessionTestBuilder.buildCompatibility(named: "observerRotationDidResetTest", waitsForInstall: true)
        let initialId = try XCTUnwrap(session.currentSessionId)
        let recorder = SessionResetRecorder { notification in
            if notification.object as? String == initialId {
                session.rotateSession(previousSessionId: initialId)
            }
        }
        let passiveRecorder = SessionResetRecorder()

        session.releaseInitialSessionNotification()
        let newId = try XCTUnwrap(session.currentSessionId)

        XCTAssertEqual(
            recorder.posts(naming: [initialId, newId]),
            [.didReset(initialId), .willReset(initialId), .didReset(newId, previous: initialId)]
        )

        let didResets: [SessionResetRecorder.Post] = [.didReset(initialId), .didReset(newId, previous: initialId)]
        XCTAssertEqual(passiveRecorder.didResets(naming: [initialId, newId]), didResets)
    }

    /// A rotation whose closing session an observer of an earlier did-reset has replaced does not happen.
    ///
    /// A rotation first posts the did-resets that still wait for the main queue. An observer of one of them
    /// that rotates the session closes the session that the rotation was going to close.
    func testRotationSkipsSessionReplacedByObserver() throws {
        let session = DefaultSessionTestBuilder.buildCompatibility(named: "replacedByObserverDidResetTest", waitsForInstall: true)
        let initialId = try XCTUnwrap(session.currentSessionId)
        var observerSessionId: String?
        let recorder = SessionResetRecorder { notification in
            if notification.object as? String == initialId, observerSessionId == nil {
                session.rotateSession(previousSessionId: initialId)
                observerSessionId = session.currentSessionId
            }
        }
        let passiveRecorder = SessionResetRecorder()

        // The release waits for the main queue, so the rotation below posts it first
        runOffMainThread {
            session.releaseInitialSessionNotification()
        }
        session.rotateSession(previousSessionId: initialId)
        drainMainQueue()

        let newId = try XCTUnwrap(observerSessionId, "The observer did not rotate the session.")
        XCTAssertEqual(session.currentSessionId, newId, "Only the observer's rotation happened.")
        XCTAssertEqual(
            recorder.posts(naming: [initialId, newId]),
            [.didReset(initialId), .willReset(initialId), .didReset(newId, previous: initialId)]
        )

        let didResets: [SessionResetRecorder.Post] = [.didReset(initialId), .didReset(newId, previous: initialId)]
        XCTAssertEqual(passiveRecorder.didResets(naming: [initialId, newId]), didResets)
    }


    // MARK: - Public key

    func testPreviousSessionIdUserInfoKey() {
        XCTAssertEqual(Session.previousSessionIdUserInfoKey, "previousSessionId")
        XCTAssertEqual(Session.previousSessionIdUserInfoKey, DefaultSession.previousSessionIdUserInfoKey)
    }
}


#if os(iOS) || os(tvOS) || os(visionOS)

    extension DefaultSessionTests {

        // MARK: - Refreshes

        /// A session does not rotate on a lifecycle change before ``DefaultSession/startRefreshing()``.
        ///
        /// The foreground entry is recorded, and ``DefaultSession/startRefreshing()`` handles it: it sees the
        /// background stay that is still marked, and rotates the session.
        func testLifecycleDoesNotRotateBeforeRefreshingStarts() throws {
            let session = DefaultSessionTestBuilder.buildCompatibility(named: "notRefreshingDidResetTest", waitsForInstall: true)
            session.releaseInitialSessionNotification()
            let recorder = SessionResetRecorder()
            let previousId = try XCTUnwrap(session.currentSessionId)
            session.testSessionTimeout = 0.5
            session.enterBackground = Date().addingTimeInterval(-1)

            NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
            XCTAssertEqual(session.currentSessionId, previousId)
            XCTAssertEqual(recorder.posts(naming: [previousId]), [], "The foreground entry waits for refreshing to start.")

            session.startRefreshing()
            let newId = try XCTUnwrap(session.currentSessionId)

            XCTAssertNotEqual(newId, previousId)
            XCTAssertEqual(recorder.posts(naming: [previousId, newId]), [.willReset(previousId), .didReset(newId)])
        }

        /// A background stay that ends before ``DefaultSession/startRefreshing()`` still rotates the session.
        ///
        /// An installation off the main thread can run while the user leaves the app and comes back. The
        /// session observes the lifecycle from `init`, so the background entry is marked, and the compatibility
        /// session rotates once when refreshing starts, after the first session's did-reset.
        func testBackgroundStayBeforeRefreshingStartsRotatesOnce() throws {
            let session = DefaultSessionTestBuilder.buildCompatibility(named: "stayBeforeRefreshingDidResetTest", waitsForInstall: true)
            let recorder = SessionResetRecorder()
            let initialId = try XCTUnwrap(session.currentSessionId)
            session.testSessionTimeout = 0.2

            NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            XCTAssertNotNil(session.enterBackground, "The background entry is marked before refreshing starts.")

            simulateMainThreadWait(duration: 0.5)
            NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
            XCTAssertEqual(session.currentSessionId, initialId, "The session does not rotate before refreshing starts.")

            session.releaseInitialSessionNotification()
            session.startRefreshing()
            let newId = try XCTUnwrap(session.currentSessionId)

            // Later calls do nothing
            session.startRefreshing()

            XCTAssertNotEqual(newId, initialId)
            XCTAssertEqual(session.currentSessionId, newId)
            XCTAssertNil(session.enterBackground, "The foreground entry clears the background mark.")
            XCTAssertEqual(
                recorder.posts(naming: [initialId, newId]),
                [.didReset(initialId), .willReset(initialId), .didReset(newId)]
            )
        }

        /// A short background stay before ``DefaultSession/startRefreshing()`` rotates nothing.
        func testShortBackgroundStayBeforeRefreshingStartsKeepsSession() throws {
            let session = DefaultSessionTestBuilder.buildCompatibility(named: "shortStayBeforeRefreshingDidResetTest", waitsForInstall: true)
            let recorder = SessionResetRecorder()
            let initialId = try XCTUnwrap(session.currentSessionId)
            session.testSessionTimeout = 30

            NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
            session.startRefreshing()

            XCTAssertEqual(session.currentSessionId, initialId)
            XCTAssertNil(session.enterBackground, "The foreground entry clears the background mark.")
            XCTAssertEqual(recorder.posts(naming: [initialId]), [])
        }

        /// A foreground entry before ``DefaultSession/startRefreshing()`` ends the background stay at once.
        ///
        /// The time between the foreground entry and ``DefaultSession/startRefreshing()`` does not count
        /// toward the background timeout, so a stay within the timeout rotates nothing.
        ///
        /// A test clock and a center of its own keep wall-clock time and other tests' observers out.
        func testForegroundTimeBeforeRefreshingStartsDoesNotCount() throws {
            let clock = TestClock(now: Date())
            let center = NotificationCenter()
            let session = DefaultSessionTestBuilder.buildCompatibility(
                named: "foregroundTimeBeforeRefreshingDidResetTest",
                clock: { clock.now },
                notificationCenter: center
            )
            let recorder = SessionResetRecorder(notificationCenter: center)
            let initialId = try XCTUnwrap(session.currentSessionId)
            session.testSessionTimeout = 1
            session.enterBackground = clock.now.addingTimeInterval(-0.5)

            center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
            clock.advance(by: 1)
            session.startRefreshing()

            XCTAssertEqual(session.currentSessionId, initialId)
            XCTAssertNil(session.enterBackground, "The foreground entry clears the background mark.")
            XCTAssertEqual(recorder.posts(naming: [initialId]), [])
        }


        // MARK: - Background timeout triggers

        /// At the foreground entry, the lifecycle handler rotates the session after the background timeout.
        ///
        /// The deadline call that comes next sees no background stay and does not rotate it again.
        func testForegroundEntryAfterBackgroundTimeoutPostsOnce() throws {
            let session = DefaultSessionTestBuilder.buildCompatibility(named: "foregroundEntryDidResetTest")
            let recorder = SessionResetRecorder()
            let previousId = try XCTUnwrap(session.currentSessionId)
            session.testSessionTimeout = 0.5
            session.enterBackground = Date().addingTimeInterval(-1)

            NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
            let newId = try XCTUnwrap(session.currentSessionId)

            // A deadline call could run in this time
            simulateMainThreadWait(duration: 1.5)

            XCTAssertNotEqual(newId, previousId)
            XCTAssertEqual(session.currentSessionId, newId)
            XCTAssertEqual(recorder.posts(naming: [previousId, newId]), [.willReset(previousId), .didReset(newId)])
        }

        /// In the background, a deadline call rotates the session after the background timeout.
        ///
        /// The foreground entry that follows sees no background stay and does not rotate it again.
        func testTimerRotationAfterBackgroundTimeoutPostsOnce() throws {
            let session = DefaultSessionTestBuilder.buildCompatibility(named: "timerRotationDidResetTest")
            let recorder = SessionResetRecorder()
            let previousId = try XCTUnwrap(session.currentSessionId)
            let rotated = expectation(forNotification: DefaultSession.sessionDidResetNotification, object: nil) { _ in
                // Sessions of other tests post the same notification
                session.currentSessionId != previousId
            }
            session.testSessionTimeout = 0.5
            session.enterBackground = Date().addingTimeInterval(-1)
            session.synchronized {
                session.scheduleDeadlineLocked()
            }

            wait(for: [rotated], timeout: 5)
            let newId = try XCTUnwrap(session.currentSessionId)

            NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
            simulateMainThreadWait(duration: 1.5)

            XCTAssertEqual(session.currentSessionId, newId)
            XCTAssertEqual(recorder.posts(naming: [previousId, newId]), [.willReset(previousId), .didReset(newId)])
        }
    }

#endif
