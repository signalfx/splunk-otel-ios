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

import OpenTelemetryApi
import XCTest

@testable import SplunkAgent
@testable import SplunkCustomTracking

extension DefaultSessionTests {

    // MARK: - Lookups after the termination close

    /// Signals emitted after the termination close retain the current session through export policy.
    func testLaterTerminationEventKeepsSession() throws {
        restoreOpenTelemetryGlobalsAtTeardown()
        for compatibility in [false, true] {
            try assertTerminationSignalsKeepSession(compatibility: compatibility)
        }
    }

    private func assertTerminationSignalsKeepSession(compatibility: Bool) throws {
        let id = "0123456789abcdef0123456789abcdef"
        let clock = TestClock(now: Date())
        let center = NotificationCenter()
        let model = SessionsModel(storage: UserDefaultsStorageTestBuilder.buildCleanStorage(named: UUID().uuidString))
        let session = DefaultSession(
            sessionsModel: model,
            allowBackgroundSessionCreation: compatibility,
            clock: { clock.now },
            idGenerator: { id },
            notificationCenter: center,
            applicationActivity: { .active },
            scheduleDeadline: { _, _ in nil }
        )
        let spanName = "terminating-span-\(compatibility)"
        let eventName = "terminating-event-\(compatibility)"
        let spanSeen = expectation(description: spanName)
        let eventSeen = expectation(description: eventName)
        let configuration = ConfigurationTestBuilder.buildDefaultWithoutEndpoint()
            .spanInterceptor { span in
                if span.name == spanName || span.name == eventName {
                    XCTAssertEqual(span.attributes["session.id"], .string(id))
                    (span.name == spanName ? spanSeen : eventSeen).fulfill()
                }
                return nil
            }
        let agent = try AgentTestBuilder.build(with: configuration, session: session)
        stopAtTeardown(agent)
        let eventManager = try DefaultEventManager(with: configuration, agent: agent)
        agent.eventManager = eventManager

        clock.advance(by: 10)
        center.post(name: UIApplication.willTerminateNotification, object: nil)
        XCTAssertEqual(model.sessions.first?.end, clock.now)
        XCTAssertEqual(model.sessions.first?.closed, true)

        clock.advance(by: 0.001)
        let tracer = OpenTelemetry.instance.tracerProvider.get(instrumentationName: "TerminationTests")
        let span = tracer.spanBuilder(spanName: spanName).setStartTime(time: clock.now).startSpan()
        span.end()
        var metadata = CustomTrackingMetadata()
        metadata.timestamp = clock.now
        eventManager.publish(
            data: CustomTrackingData(name: eventName, component: "custom-event", attributes: [:]),
            metadata: metadata
        ) { XCTAssertTrue($0) }

        wait(for: [spanSeen, eventSeen], timeout: 5)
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
    func testStoredTerminationBoundsSessionAtLaunch() {
        let center = NotificationCenter()
        let fixture = makeFixture(activity: .active, notificationCenter: center)
        fixture.session.activate()
        fixture.clock.advance(by: 30)
        center.post(name: UIApplication.willTerminateNotification, object: nil)

        let end = fixture.clock.now
        let reloaded = SessionsModel(storage: fixture.historyStorage)
        XCTAssertEqual(reloaded.sessions.first?.closed, true)
        XCTAssertEqual(reloaded.sessions.first?.end, end)
        let nextLaunch = DefaultSession(
            sessionsModel: reloaded,
            clock: { end + 60 },
            notificationCenter: NotificationCenter(),
            applicationActivity: { .inactive },
            scheduleDeadline: { _, _ in nil }
        )

        XCTAssertEqual(nextLaunch.sessionId(for: end), "session-1")
        XCTAssertNil(nextLaunch.sessionId(for: end + 0.001))
    }


    // MARK: - Termination during installation

    /// A rotation whose will-reset notification is still being posted when the app terminates opens
    /// no session.
    ///
    /// `startRefreshing()` runs on the installing thread, which can be another thread. Its first refresh
    /// posts will-reset there while the main thread handles `willTerminateNotification`. The termination
    /// keeps the session current, so the rotation must see the termination itself.
    func testTerminationDuringWillResetOpensNoSession() throws {
        let fixture = try SessionLifecycleFixture(activity: .active, allowBackgroundSessionCreation: true)
        fixture.session.activate(waitsForInstall: true)
        fixture.session.releaseInitialSessionNotification()
        fixture.log.clear()
        fixture.clock.advance(by: 14_401)

        let isInWillReset = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let observer = fixture.center.addObserver(
            forName: DefaultSession.sessionWillResetNotification,
            object: nil,
            queue: nil
        ) { _ in
            isInWillReset.signal()
            XCTAssertEqual(resume.wait(timeout: .now() + 5), .success)
        }
        defer {
            resume.signal()
            fixture.center.removeObserver(observer)
        }

        let refreshed = expectation(description: "The first refresh returned")
        DispatchQueue.global()
            .async {
                fixture.session.startRefreshing()
                refreshed.fulfill()
            }

        guard isInWillReset.wait(timeout: .now() + 5) == .success else {
            XCTFail("Refresh did not reach the will-reset observer")
            return
        }

        fixture.terminate()
        resume.signal()

        // Waiting runs the main queue, where a did-reset from the other thread would be posted
        wait(for: [refreshed], timeout: 5)
        simulateMainThreadWait(duration: 0.2)

        XCTAssertEqual(fixture.session.currentSessionId, "session-1")
        XCTAssertEqual(fixture.model.sessions.map(\.id), ["session-1"])
        XCTAssertNotNil(fixture.model.sessions.first?.end)
        XCTAssertEqual(fixture.log.entries, ["will:session-1 current:session-1"])
    }

    /// An activation during installation creates no session once the app is terminating.
    func testTerminationDuringInstallCreatesNoSession() throws {
        let fixture = try SessionLifecycleFixture(activity: .inactive)
        fixture.session.activate(waitsForInstall: true)
        fixture.becomeActive()
        fixture.terminate()

        fixture.session.startRefreshing()

        XCTAssertNil(fixture.session.currentSessionId)
        XCTAssertTrue(fixture.model.sessions.isEmpty)
        XCTAssertTrue(fixture.log.entries.isEmpty)
    }
}
