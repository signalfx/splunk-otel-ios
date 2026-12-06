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
        let timestamp = fixture.clock.now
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
            fixture.session.rotateSession(expectedId: expectedId, previousSessionId: expectedId, at: timestamp)
        }

        // A rotation on another thread posts its did-reset notification later, on the main queue.
        drainMainQueue()

        XCTAssertEqual(willResetCount.value, 1)
        XCTAssertEqual(didResetCount.value, 1)
        XCTAssertEqual(fixture.session.currentSessionId, "session-2")
        XCTAssertEqual(fixture.model.sessions.map(\.id), ["session-1", "session-2"])
    }

    func testExpiryDuringRotationNoSecondWillReset() throws {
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

        session.rotateSession(expectedId: expectedId, previousSessionId: expectedId, at: fixture.clock.now)

        XCTAssertEqual(willResetIds, [expectedId])
        XCTAssertNil(session.currentSessionId)
        XCTAssertEqual(resets.events.filter { $0.hasPrefix("did:") }, ["did:nil previous:session-1 current:nil"])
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
                session.rotateSession(expectedId: sessionId, previousSessionId: sessionId, at: fixture.clock.now)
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

    /// An expiry that resumes after a newer session's expiry claimed the will-reset notification
    /// leaves that claim in place, so a rotation of the newer session posts no second will-reset.
    ///
    /// The first expiry of session 1 stalls in its will-reset observer while a second expiry closes
    /// session 1 and an expiry of session 2 takes the claim.
    func testStaleExpiryKeepsNewerWillResetClaim() throws {
        let center = NotificationCenter()
        let fixture = makeFixture(activity: .active, notificationCenter: center)
        let session = fixture.session
        let now = fixture.clock.now
        let willResetCounts = ["session-1": LockedCounter(), "session-2": LockedCounter()]
        let inside = ["session-1": DispatchSemaphore(value: 0), "session-2": DispatchSemaphore(value: 0)]
        let release = ["session-1": DispatchSemaphore(value: 0), "session-2": DispatchSemaphore(value: 0)]

        // The first will-reset of each session stalls its expiry until the test releases it.
        let observer = center.addObserver(
            forName: DefaultSession.sessionWillResetNotification,
            object: nil,
            queue: nil
        ) { notification in
            let sessionId = notification.object as? String ?? ""
            willResetCounts[sessionId]?.increment()

            if willResetCounts[sessionId]?.value == 1 {
                inside[sessionId]?.signal()
                _ = release[sessionId]?.wait(timeout: .now() + 10)
            }
        }
        defer { center.removeObserver(observer) }

        session.activate()
        let first = try XCTUnwrap(session.currentSessionId)

        let firstExpiry = DispatchGroup()
        DispatchQueue.global()
            .async(group: firstExpiry) {
                session.endSession(expectedId: first, at: now, isExpiry: true)
            }
        XCTAssertEqual(inside[first]?.wait(timeout: .now() + 10), .success)

        // A second expiry sees the claim, skips the notification and closes session 1.
        session.endSession(expectedId: first, at: now, isExpiry: true)
        session.createSessionForActivationIfNeeded()
        let second = try XCTUnwrap(session.currentSessionId)

        let secondExpiry = DispatchGroup()
        DispatchQueue.global()
            .async(group: secondExpiry) {
                session.endSession(expectedId: second, at: now, isExpiry: true)
            }
        XCTAssertEqual(inside[second]?.wait(timeout: .now() + 10), .success)

        // The first expiry resumes while session 2's expiry holds the claim.
        release[first]?.signal()
        XCTAssertEqual(firstExpiry.wait(timeout: .now() + 10), .success)

        // A rotation of session 2 finds the claim and returns.
        session.rotateSession(expectedId: second, previousSessionId: second, at: now)
        release[second]?.signal()
        XCTAssertEqual(secondExpiry.wait(timeout: .now() + 10), .success)

        XCTAssertEqual(willResetCounts[first]?.value, 1)
        XCTAssertEqual(willResetCounts[second]?.value, 1)
        XCTAssertNil(session.currentSessionId)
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
