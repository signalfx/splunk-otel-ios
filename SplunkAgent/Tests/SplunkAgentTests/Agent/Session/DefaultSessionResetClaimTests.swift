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

import Foundation
import XCTest

@testable import SplunkAgent

extension DefaultSessionTests {

    // MARK: - Reset notifications

    func testConcurrentRotationsPostOneWillReset() throws {
        let center = NotificationCenter()
        let fixture = makeFixture(activity: .active, notificationCenter: center)
        let willResetCount = LockedCounter()
        let observer = center.addObserver(
            forName: DefaultSession.sessionWillResetNotification,
            object: nil,
            queue: nil
        ) { _ in
            willResetCount.increment()
        }
        defer { center.removeObserver(observer) }

        fixture.session.activate()
        let expectedId = try XCTUnwrap(fixture.session.currentSessionId)
        let didResetCount = LockedCounter()
        let didResetObserver = center.addObserver(
            forName: DefaultSession.sessionDidResetNotification,
            object: nil,
            queue: nil
        ) { _ in
            didResetCount.increment()
        }
        defer { center.removeObserver(didResetObserver) }

        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            fixture.session.rotateSession(expectedId: expectedId, previousSessionId: expectedId, backgroundRevision: nil)
        }

        // A rotation on another thread posts its did-reset notification later, on the main queue.
        drainMainQueue()

        XCTAssertEqual(willResetCount.value, 1)
        XCTAssertEqual(didResetCount.value, 1)
        XCTAssertEqual(fixture.session.currentSessionId, "session-2")
        XCTAssertEqual(fixture.model.sessions.map(\.id), ["session-1", "session-2"])
    }

    func testCompetingExpiryLeavesRotationToItsOwner() throws {
        let center = NotificationCenter()
        let fixture = makeFixture(activity: .active, notificationCenter: center)
        let session = fixture.session
        var willResetIds: [String] = []
        let observer = center.addObserver(
            forName: DefaultSession.sessionWillResetNotification,
            object: nil,
            queue: nil
        ) { notification in
            guard let sessionId = notification.object as? String else {
                return
            }

            willResetIds.append(sessionId)

            // The expiry runs after the rotation has claimed the notification and before the
            // rotation takes the access queue again.
            if willResetIds.count == 1 {
                session.endSession(expectedId: sessionId, at: fixture.clock.now, isExpiry: true)
            }
        }
        defer { center.removeObserver(observer) }

        session.activate()
        let expectedId = try XCTUnwrap(session.currentSessionId)
        let resets = observeResets(of: session, in: center)
        defer { resets.stop() }

        session.rotateSession(expectedId: expectedId, previousSessionId: expectedId, backgroundRevision: nil)

        XCTAssertEqual(willResetIds, [expectedId])
        XCTAssertEqual(session.currentSessionId, "session-2")
        XCTAssertEqual(resets.events.filter { $0.hasPrefix("did:") }, ["did:session-2 previous:session-1 current:session-2"])
    }

    func testRotationDuringExpiryNoSecondWillReset() throws {
        let center = NotificationCenter()
        let fixture = makeFixture(activity: .active, notificationCenter: center)
        let session = fixture.session
        var willResetIds: [String] = []
        let observer = center.addObserver(
            forName: DefaultSession.sessionWillResetNotification,
            object: nil,
            queue: nil
        ) { notification in
            guard let sessionId = notification.object as? String else {
                return
            }

            willResetIds.append(sessionId)

            // The rotation runs after the expiry has claimed the notification and before the
            // expiry closes the session.
            if willResetIds.count == 1 {
                session.rotateSession(expectedId: sessionId, previousSessionId: sessionId, backgroundRevision: nil)
            }
        }
        defer { center.removeObserver(observer) }

        session.activate()
        let expectedId = try XCTUnwrap(session.currentSessionId)
        let resets = observeResets(of: session, in: center)
        defer { resets.stop() }

        session.endSession(expectedId: expectedId, at: fixture.clock.now, isExpiry: true)

        XCTAssertEqual(willResetIds, [expectedId])
        XCTAssertNil(session.currentSessionId)
        XCTAssertEqual(resets.events.filter { $0.hasPrefix("did:") }, ["did:nil previous:session-1 current:nil"])
        XCTAssertEqual(fixture.model.sessions.map(\.id), ["session-1"])
    }

    func testCompetingExpiryKeepsOwnerAndStaleExpiryLeavesNextSession() throws {
        let fixture = try SessionLifecycleFixture(activity: .active)
        let session = fixture.session
        session.activate()
        let first = try XCTUnwrap(session.currentSessionId)
        fixture.log.clear()
        let now = fixture.clock.now
        let inside = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let observer = fixture.center.addObserver(
            forName: DefaultSession.sessionWillResetNotification,
            object: nil,
            queue: nil
        ) { notification in
            // Pause the owner on the worker. The competing and stale expiry calls run on the test thread.
            guard !Thread.isMainThread, notification.object as? String == first else {
                return
            }

            inside.signal()
            XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
        }
        defer {
            release.signal()
            fixture.center.removeObserver(observer)
        }

        let firstExpiry = DispatchGroup()
        DispatchQueue.global()
            .async(group: firstExpiry) {
                session.endSession(expectedId: first, at: now, isExpiry: true)
            }
        guard inside.wait(timeout: .now() + 10) == .success else {
            XCTFail("The owning expiry did not reach its will-reset observer")

            return
        }

        session.endSession(expectedId: first, at: now, isExpiry: true)
        XCTAssertEqual(session.currentSessionId, first)
        XCTAssertEqual(session.synchronized { session.willResetSessionId }, first)
        XCTAssertFalse(fixture.log.entries.contains { $0.hasPrefix("did:") })

        release.signal()
        guard firstExpiry.wait(timeout: .now() + 10) == .success else {
            XCTFail("The owning expiry did not finish")

            return
        }

        drainMainQueue()
        XCTAssertNil(session.currentSessionId)

        fixture.becomeActive()
        let second = try XCTUnwrap(session.currentSessionId)
        session.endSession(expectedId: first, at: now, isExpiry: true)

        XCTAssertEqual(session.currentSessionId, "session-2")
        let resets = fixture.log.entries.filter { $0.hasPrefix("will:") || $0.hasPrefix("did:") }
        XCTAssertEqual(resets, ["will:\(first) current:\(first)", "did:nil previous:\(first) current:nil", "did:\(second) current:\(second)"])
    }

    // MARK: - Expiry of a session that is not current

    /// An expiry that names a session other than the current one ends nothing and posts nothing.
    func testExpiryOfOtherSessionChangesNothing() {
        let center = NotificationCenter()
        let fixture = makeFixture(activity: .active, notificationCenter: center)
        fixture.session.activate()
        let resets = observeResets(of: fixture.session, in: center)
        defer { resets.stop() }

        fixture.session.endSession(expectedId: "not-the-current-session", at: fixture.clock.now, isExpiry: true)

        XCTAssertEqual(fixture.session.currentSessionId, "session-1")
        XCTAssertEqual(fixture.model.sessions.map(\.id), ["session-1"])
        XCTAssertTrue(resets.events.isEmpty)
    }

    /// An expiry that runs after the termination notification leaves the session open, as the
    /// termination keeps it for the data the app still sends.
    func testExpiryWhileTerminatingChangesNothing() {
        let center = NotificationCenter()
        let fixture = makeFixture(activity: .active, notificationCenter: center)
        fixture.session.activate()
        center.post(name: UIApplication.willTerminateNotification, object: nil)
        let resets = observeResets(of: fixture.session, in: center)
        defer { resets.stop() }

        fixture.session.endSession(expectedId: "session-1", at: fixture.clock.now, isExpiry: true)

        XCTAssertEqual(fixture.session.currentSessionId, "session-1")
        XCTAssertTrue(resets.events.isEmpty)
    }
}
