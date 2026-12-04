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

import SplunkCommon
import SplunkOpenTelemetry
import XCTest

@testable import SplunkAgent

extension DefaultSessionTests {

    // MARK: - Did-reset notification

    /// Foreground-aware mode posts did-reset for the first session, a rotation, an end without a
    /// replacement and the next session after the gap, and nothing at termination.
    func testDidResetMomentsInForegroundAwareMode() {
        let center = NotificationCenter()
        let scheduler = ManualDeadlineScheduler()
        let fixture = makeFixture(activity: .active, notificationCenter: center, scheduler: scheduler)
        fixture.session.testSessionTimeout = 900
        fixture.session.testMaxSessionLength = 14_400
        let resets = observeResets(of: fixture.session, in: center)
        defer { resets.stop() }

        fixture.session.activate()

        fixture.clock.advance(by: 14_401)
        scheduler.runDue(at: fixture.clock.now)

        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        fixture.clock.advance(by: 901)
        scheduler.runDue(at: fixture.clock.now)

        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        center.post(name: UIApplication.willTerminateNotification, object: nil)

        XCTAssertEqual(
            resets.events,
            [
                "did:session-1 current:session-1",
                "will:session-1 current:session-1",
                "did:session-2 previous:session-1 current:session-2",
                "will:session-2 current:session-2",
                "did:nil previous:session-2 current:nil",
                "did:session-3 current:session-3"
            ]
        )
    }

    /// Compatibility mode posts did-reset for the first session at activation and for each
    /// rotation, after the background timeout and at the maximum length, and nothing at termination.
    ///
    /// The rotation after the background timeout has no previous ID, like its `session.start`.
    func testDidResetMomentsInCompatibilityMode() {
        let center = NotificationCenter()
        let scheduler = ManualDeadlineScheduler()
        let fixture = makeFixture(
            activity: .background,
            allowBackgroundSessionCreation: true,
            notificationCenter: center,
            scheduler: scheduler
        )
        fixture.session.testSessionTimeout = 900
        fixture.session.testMaxSessionLength = 14_400
        let resets = observeResets(of: fixture.session, in: center)
        defer { resets.stop() }

        fixture.session.activate()

        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        fixture.clock.advance(by: 901)
        scheduler.runDue(at: fixture.clock.now)
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)

        fixture.clock.advance(by: 14_401)
        scheduler.runDue(at: fixture.clock.now)
        center.post(name: UIApplication.willTerminateNotification, object: nil)

        XCTAssertEqual(
            resets.events,
            [
                "did:session-1 current:session-1",
                "will:session-1 current:session-1",
                "did:session-2 current:session-2",
                "will:session-2 current:session-2",
                "did:session-3 previous:session-2 current:session-3"
            ]
        )
    }

    /// In compatibility mode, did-reset reports the same previous ID as the new session's
    /// `session.start` event: none after the background timeout, and the rotated session at the
    /// maximum length.
    func testCompatDidResetPreviousIdMatchesStart() throws {
        let center = NotificationCenter()
        let scheduler = ManualDeadlineScheduler()
        let fixture = makeFixture(
            activity: .background,
            allowBackgroundSessionCreation: true,
            notificationCenter: center,
            scheduler: scheduler
        )
        fixture.session.testSessionTimeout = 900
        fixture.session.testMaxSessionLength = 14_400
        var didResets: [Notification] = []
        let observer = center.addObserver(
            forName: Session.sessionDidResetNotification,
            object: nil,
            queue: nil
        ) { notification in
            didResets.append(notification)
        }
        defer { center.removeObserver(observer) }

        let configuration = try ConfigurationTestBuilder.buildDefault()
        let agent = try AgentTestBuilder.build(with: configuration, session: fixture.session)
        agent.eventManager = try DefaultEventManager(with: configuration, agent: agent)
        let eventManager = try XCTUnwrap(agent.eventManager as? DefaultEventManager)
        let logEventProcessor = try XCTUnwrap(eventManager.logEventProcessor as? OTLPLogToSpanEventProcessor)

        // Releases the start of the session the last did-reset names, checks that the start and the
        // did-reset agree, and returns their IDs.
        func lastStartAndDidReset() throws -> (sessionId: String?, previousId: String?) {
            let didReset = try XCTUnwrap(didResets.last)
            let sessionId = try XCTUnwrap(didReset.object as? String)
            fixture.session.trackAcceptedTelemetry(forSessionId: sessionId)
            fixture.session.synchronized {}

            let start = try XCTUnwrap(logEventProcessor.storedLastProcessedEvent as? SessionStartEvent)
            let previous = didReset.userInfo?[Session.previousSessionIdUserInfoKey] as? String

            XCTAssertEqual(start.sessionId, didReset.object as? String)
            XCTAssertEqual(start.attributes?["session.previous_id"], previous.map(EventAttributeValue.string))

            return (start.sessionId, previous)
        }

        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        fixture.clock.advance(by: 901)
        scheduler.runDue(at: fixture.clock.now)

        let afterTimeout = try lastStartAndDidReset()
        XCTAssertEqual(didResets.count, 2)
        XCTAssertEqual(afterTimeout.sessionId, "session-2")
        XCTAssertNil(afterTimeout.previousId)

        fixture.clock.advance(by: 14_401)
        scheduler.runDue(at: fixture.clock.now)

        let afterMaximumLength = try lastStartAndDidReset()
        XCTAssertEqual(didResets.count, 3)
        XCTAssertEqual(afterMaximumLength.sessionId, "session-3")
        XCTAssertEqual(afterMaximumLength.previousId, "session-2")

        withExtendedLifetime(agent) {}
    }

    /// A rotated session's start, released by its first accepted telemetry, carries the previous ID
    /// that did-reset reported for the rotation.
    func testReleasedStartCarriesDidResetPreviousId() throws {
        let fixture = try SessionLifecycleFixture(activity: .active)
        let recorder = RecordingEventManager()
        fixture.agent.eventManager = recorder
        var previousIds: [String?] = []
        let observer = fixture.center.addObserver(
            forName: Session.sessionDidResetNotification,
            object: nil,
            queue: nil
        ) { notification in
            previousIds.append(notification.userInfo?[Session.previousSessionIdUserInfoKey] as? String)
        }
        defer { fixture.center.removeObserver(observer) }

        fixture.session.activate()
        let firstSessionId = try XCTUnwrap(fixture.session.currentSessionId)
        fixture.session.rotateSession(previousSessionId: firstSessionId)
        let rotatedSessionId = try XCTUnwrap(fixture.session.currentSessionId)
        let didResetPreviousId = try XCTUnwrap(previousIds.last.flatMap(\.self))
        XCTAssertEqual(didResetPreviousId, firstSessionId)
        XCTAssertTrue(recorder.sessionStartEvents.isEmpty)

        fixture.session.trackAcceptedTelemetry(forSessionId: rotatedSessionId)
        fixture.session.synchronized {}

        let start = try XCTUnwrap(recorder.sessionStartEvents.first)
        XCTAssertEqual(recorder.sessionStartEvents.count, 1)
        XCTAssertEqual(start.sessionId, rotatedSessionId)
        XCTAssertEqual(start.attributes?["session.previous_id"], .string(didResetPreviousId))
    }

    func testDidResetCarriesPreviousIdDocumentedKey() {
        let center = NotificationCenter()
        let fixture = makeFixture(activity: .active, notificationCenter: center)
        var notifications: [Notification] = []
        let observer = center.addObserver(
            forName: Session.sessionDidResetNotification,
            object: nil,
            queue: nil
        ) { notification in
            notifications.append(notification)
        }
        defer { center.removeObserver(observer) }

        fixture.session.activate()
        fixture.session.rotateSession(previousSessionId: fixture.session.currentSessionId)
        fixture.session.endSession()

        XCTAssertEqual(Session.previousSessionIdUserInfoKey, "previousSessionId")
        XCTAssertEqual(notifications.map { $0.object as? String }, ["session-1", "session-2", nil])
        XCTAssertEqual(
            notifications.map { $0.userInfo?["previousSessionId"] as? String },
            [nil, "session-1", "session-2"]
        )
        XCTAssertNil(notifications.first?.userInfo)
    }
}
