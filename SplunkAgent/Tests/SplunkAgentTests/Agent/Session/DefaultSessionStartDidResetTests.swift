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

import CiscoSessionReplay
import XCTest

@testable import SplunkAgent

/// The did-reset notification follows the held `session.start` event of its session.
final class DefaultSessionStartDidResetTests: XCTestCase {

    // MARK: - Did-reset notification

    /// The first session's did-reset follows its held start, so telemetry from an observer releases it.
    func testInitialSessionDidResetFollowsHeldStart() throws {
        let (defaultSession, eventManager) = try buildSession(named: "initialDidResetStartTest", waitsForInstall: true)
        let sessionId = try XCTUnwrap(defaultSession.currentSessionId)
        let recorder = SessionResetRecorder { notification in
            if notification.object as? String == sessionId {
                defaultSession.trackAcceptedTelemetry(forSessionId: sessionId)
            }
        }
        let sent = expectSessionStart(from: eventManager)
        defaultSession.releaseInitialSessionNotification()
        wait(for: [sent], timeout: 1)

        let event = try XCTUnwrap(eventManager.sentEvents.first)
        XCTAssertEqual(event.sessionId, sessionId)
        XCTAssertNil(event.attributes?["session.previous_id"])
        XCTAssertEqual(recorder.posts(naming: [sessionId]), [.didReset(sessionId)])
    }

    /// A rotation's did-reset follows the new session's held start and carries its previous session ID.
    func testRotationDidResetCarriesPreviousIdOfHeldStart() throws {
        let (defaultSession, eventManager) = try buildSession(named: "rotationDidResetStartTest")
        let previousSessionId = try XCTUnwrap(defaultSession.currentSessionId)
        let recorder = SessionResetRecorder { notification in
            if let sessionId = notification.object as? String, sessionId == defaultSession.currentSessionId {
                defaultSession.trackAcceptedTelemetry(forSessionId: sessionId)
            }
        }

        let sent = expectSessionStart(from: eventManager)
        defaultSession.rotateSession(previousSessionId: previousSessionId)
        wait(for: [sent], timeout: 1)

        let newSessionId = try XCTUnwrap(defaultSession.currentSessionId)
        let event = try XCTUnwrap(eventManager.sentEvents.first)
        let didReset = try XCTUnwrap(recorder.posts(naming: [newSessionId]).last)
        XCTAssertEqual(event.sessionId, newSessionId)
        XCTAssertEqual(didReset, .didReset(newSessionId, previous: previousSessionId))
        XCTAssertEqual(event.attributes?["session.previous_id"], didReset.previousSessionId.map { .string($0) })
    }


    // MARK: - Private methods

    /// Builds a session linked to an agent whose event manager records the events it sends.
    ///
    /// With `waitsForInstall`, the session is created in compatibility mode and its notifications wait for
    /// `releaseInitialSessionNotification()`, as `SplunkRum.install` makes them; without it, the app is active
    /// and the agent's activation creates and announces the session.
    private func buildSession(named name: String, waitsForInstall: Bool = false) throws -> (DefaultSession, MockEventManager) {
        // Building the event manager registers its tracer and logger providers globally
        restoreOpenTelemetryGlobalsAtTeardown()

        let configuration = try ConfigurationTestBuilder.buildDefault()
        let defaultSession = DefaultSession(
            sessionsModel: SessionsModel(storage: UserDefaultsStorageTestBuilder.buildCleanStorage(named: name)),
            allowBackgroundSessionCreation: waitsForInstall,
            applicationActivity: { .active },
            scheduleDeadline: { _, _ in nil }
        )

        if waitsForInstall {
            defaultSession.activate(waitsForInstall: true)
        }

        let agent = try AgentTestBuilder.build(with: configuration, session: defaultSession)
        defaultSession.attachOwner(agent)

        let eventManager = try MockEventManager(with: configuration, agent: agent)
        agent.eventManager = eventManager
        stopAtTeardown(agent)
        addTeardownBlock {
            withExtendedLifetime(agent) {}
        }

        return (defaultSession, eventManager)
    }

    /// Returns an expectation fulfilled when the event manager sends a session start event.
    private func expectSessionStart(from eventManager: MockEventManager) -> XCTestExpectation {
        let sessionStart = expectation(description: "session.start sent")

        eventManager.sentEventHandler = { event in
            if event.name == "session.start" {
                sessionStart.fulfill()
            }
        }

        return sessionStart
    }
}
