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
@testable import SplunkCustomTracking
@testable import SplunkOpenTelemetry

extension DefaultSessionTests {

    // MARK: - Lookups after the termination close

    /// A custom event tracked by a `willTerminateNotification` observer that runs after the agent's
    /// keeps the session that `state.id` and spans from the same observer still report.
    ///
    /// `DefaultSession` registers its observers when it is created, during installation, so an app
    /// observer registered later runs after it.
    func testLaterTerminationEventKeepsSession() throws {
        for allowBackgroundSessionCreation in [false, true] {
            let mode = allowBackgroundSessionCreation ? "compatibility mode" : "foreground-aware mode"
            let center = NotificationCenter()
            let fixture = makeFixture(
                activity: .active,
                allowBackgroundSessionCreation: allowBackgroundSessionCreation,
                notificationCenter: center
            )
            // The builder links the session to the agent and activates it
            let configuration = try ConfigurationTestBuilder.buildDefault()
            let agent = try AgentTestBuilder.build(with: configuration, session: fixture.session)
            let eventManager = try DefaultEventManager(with: configuration, agent: agent)
            agent.eventManager = eventManager
            XCTAssertEqual(fixture.session.currentSessionId, "session-1", mode)

            var currentSessionId: String?
            let observer = center.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: nil) { _ in
                fixture.clock.advance(by: 0.001)
                currentSessionId = fixture.session.currentSessionId

                var metadata = CustomTrackingMetadata()
                metadata.timestamp = fixture.clock.now
                eventManager.publish(
                    data: CustomTrackingData(name: "app_terminating", component: "custom-event", attributes: [:]),
                    metadata: metadata
                ) { _ in }
            }
            defer { center.removeObserver(observer) }

            center.post(name: UIApplication.willTerminateNotification, object: nil)

            XCTAssertEqual(currentSessionId, "session-1", "\(mode): a span started by the later observer carries the session")

            // The event that `DefaultEventManager` built and handed to its log processor
            let logEventProcessor = try XCTUnwrap(eventManager.logEventProcessor as? OTLPLogToSpanEventProcessor)
            let event = try XCTUnwrap(logEventProcessor.storedLastProcessedEvent as? CustomTrackingDataEvent, mode)
            XCTAssertEqual(event.sessionId, "session-1", "\(mode): the custom event keeps the session, so it is not dropped")
        }
    }

    /// While the app is terminating, a session that ended earlier is still bounded by its stored end.
    func testTerminationBoundsEarlierSessionByEnd() {
        let center = NotificationCenter()
        let fixture = makeFixture(activity: .active, notificationCenter: center)
        fixture.session.activate()
        fixture.clock.advance(by: 10)
        fixture.session.endSession()
        let betweenSessions = fixture.clock.now + 10
        fixture.clock.advance(by: 20)
        fixture.session.createSessionForActivationIfNeeded()
        XCTAssertEqual(fixture.session.currentSessionId, "session-2")

        center.post(name: UIApplication.willTerminateNotification, object: nil)

        XCTAssertNil(fixture.session.sessionId(for: betweenSessions))
        XCTAssertEqual(fixture.session.sessionId(for: fixture.clock.now + 0.001), "session-2")
    }

    /// At the next launch the agent is not terminating, so the stored end bounds the terminated
    /// session.
    func testStoredTerminationBoundsSessionAtLaunch() throws {
        let center = NotificationCenter()
        let fixture = makeFixture(activity: .active, notificationCenter: center)
        fixture.session.activate()
        fixture.clock.advance(by: 30)
        center.post(name: UIApplication.willTerminateNotification, object: nil)

        let end = try XCTUnwrap(fixture.model.sessions.first?.end)
        let nextLaunch = DefaultSession(
            sessionsModel: fixture.model,
            clock: { end + 60 },
            notificationCenter: NotificationCenter(),
            applicationActivity: { .inactive },
            scheduleDeadline: { _, _ in nil }
        )

        XCTAssertEqual(nextLaunch.sessionId(for: end), "session-1")
        XCTAssertNil(nextLaunch.sessionId(for: end + 0.001))
    }
}
