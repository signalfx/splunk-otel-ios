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

/// Rotations that overlap: each one announces its own session, once, in the order of the rotations.
extension DefaultSessionTests {

    // MARK: - Overlapping rotations

    /// Two overlapping rotations each announce their own new session, in the order of the rotations.
    ///
    /// The first rotation pauses while it saves its new session. A second rotation on another thread
    /// starts meanwhile. Each did-reset carries the session that its rotation created, and the will-reset
    /// is posted once for each closing session.
    ///
    /// The test asserts only the order the code guarantees: the will-resets in rotation order, the
    /// did-resets in rotation order, and each will-reset before the did-reset of its own rotation. The
    /// will-reset of the second rotation and the did-reset of the first can arrive in either order,
    /// because they are posted from different queues.
    func testOverlappingRotationsAnnounceTheirOwnSessions() throws {
        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: #function)
        let writer = PausingSessionHistoryStorage()
        let session = DefaultSession(
            sessionsModel: SessionsModel(storage: storage, writer: writer),
            applicationActivity: { .active },
            scheduleDeadline: { _, _ in nil }
        )
        session.activate()
        let recorder = SessionResetRecorder()
        let firstId = try XCTUnwrap(session.currentSessionId)

        writer.pauseNextUpdate()
        let firstRotated = expectation(description: "First rotation returned")
        DispatchQueue.global()
            .async {
                session.rotateSession(previousSessionId: firstId)
                firstRotated.fulfill()
            }
        XCTAssertTrue(writer.waitUntilUpdatePaused(), "The first rotation did not save its session.")

        let secondRotated = expectation(description: "Second rotation returned")
        DispatchQueue.global()
            .async {
                session.rotateSession()
                secondRotated.fulfill()
            }

        // Gives the second rotation time to start. The result below does not depend on this wait;
        // without it, the rotations may simply not overlap.
        Thread.sleep(forTimeInterval: 0.2)
        writer.resumeUpdate()
        wait(for: [firstRotated, secondRotated], timeout: 5)
        drainMainQueue()

        let didResets = recorder.didResets(naming: [firstId])
        let secondId = try XCTUnwrap(didResets.first?.sessionId, "The first rotation was not announced.")
        let thirdId = try XCTUnwrap(session.currentSessionId)
        XCTAssertNotEqual(secondId, thirdId)
        let ids: Set = [firstId, secondId, thirdId]
        let posts = recorder.posts(naming: ids)
        XCTAssertEqual(posts.count, 4, "Something other than the two will-resets and two did-resets was posted.")
        XCTAssertEqual(
            recorder.willResets(naming: ids),
            [.willReset(firstId, isMainThread: false), .willReset(secondId, isMainThread: false)]
        )
        XCTAssertEqual(recorder.didResets(naming: ids), [.didReset(secondId, previous: firstId), .didReset(thirdId)])

        // Each will-reset comes before the did-reset of its own rotation.
        let firstWillReset = try XCTUnwrap(posts.firstIndex(of: .willReset(firstId, isMainThread: false)))
        let firstDidReset = try XCTUnwrap(posts.firstIndex(of: .didReset(secondId, previous: firstId)))
        let secondWillReset = try XCTUnwrap(posts.firstIndex(of: .willReset(secondId, isMainThread: false)))
        let secondDidReset = try XCTUnwrap(posts.firstIndex(of: .didReset(thirdId)))
        XCTAssertLessThan(firstWillReset, firstDidReset)
        XCTAssertLessThan(secondWillReset, secondDidReset)
    }

    /// A rotation that a will-reset observer starts for the closing session does nothing.
    ///
    /// The rotation that posted the will-reset has claimed the closing session, so the session
    /// rotates once and the will-reset is posted once.
    func testRotationDuringWillResetOfSameSessionDoesNothing() throws {
        let session = try DefaultSessionTestBuilder.build(named: "rotationDuringWillResetTest")
        let recorder = SessionResetRecorder()
        let closingId = try XCTUnwrap(session.currentSessionId)
        var observerSawSessionId: String?
        let observer = NotificationCenter.default.addObserver(
            forName: DefaultSession.sessionWillResetNotification,
            object: nil,
            queue: nil
        ) { notification in
            guard notification.object as? String == closingId else {
                return
            }

            session.rotateSession(previousSessionId: closingId)
            observerSawSessionId = session.currentSessionId
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        session.rotateSession(previousSessionId: closingId)
        let newId = try XCTUnwrap(session.currentSessionId)

        XCTAssertEqual(observerSawSessionId, closingId, "The observer's rotation did not replace the session.")
        XCTAssertEqual(
            recorder.posts(naming: [closingId, newId]),
            [.willReset(closingId), .didReset(newId, previous: closingId)]
        )
    }

    /// A rotation does not replace a session that something else replaced while the will-reset was posted.
    ///
    /// No code path does this today, as the claim on the closing session stops every other rotation.
    /// The observer replaces the session directly to stand for a later change that breaks that rule. The
    /// claimed rotation then leaves the replacement as the current session, announces no new session and
    /// releases its claim.
    func testRotationDoesNothingWhenWillResetObserverReplacedTheSession() throws {
        let session = try DefaultSessionTestBuilder.build(named: "replacedDuringWillResetTest")
        let recorder = SessionResetRecorder()
        let closingId = try XCTUnwrap(session.currentSessionId)
        var replacementId: String?
        let observer = NotificationCenter.default.addObserver(
            forName: DefaultSession.sessionWillResetNotification,
            object: nil,
            queue: nil
        ) { notification in
            guard notification.object as? String == closingId else {
                return
            }

            replacementId = session.synchronized {
                session.closeCurrentSessionLocked(at: Date())

                return session.createSessionLocked(at: Date(), previousSessionId: nil, screenName: nil).id
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        session.rotateSession(previousSessionId: closingId)
        drainMainQueue()

        let replacement = try XCTUnwrap(replacementId, "The observer did not replace the session.")
        XCTAssertEqual(session.currentSessionId, replacement)
        XCTAssertNil(session.willResetSessionId)
        XCTAssertEqual(recorder.posts(naming: [closingId, replacement]), [.willReset(closingId)])
    }
}
