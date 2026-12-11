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

extension DefaultSessionTests {

    // MARK: - Background handling

    func testShortBackgroundIntervalKeepsSession() {
        let fixture = makeFixture(activity: .active)
        fixture.session.testSessionTimeout = 900
        fixture.session.activate()
        let originalId = fixture.session.currentSessionId

        fixture.session.applicationDidEnterBackground()
        fixture.clock.advance(by: 899)
        fixture.session.refreshSession()
        fixture.session.applicationDidBecomeActive()

        XCTAssertEqual(fixture.session.currentSessionId, originalId)
        XCTAssertEqual(fixture.model.sessions.count, 1)
    }

    func testBackgroundTimeoutEndsNoReplacement() throws {
        let fixture = makeFixture(activity: .active)
        fixture.session.testSessionTimeout = 900
        fixture.session.activate()
        let sessionId = try XCTUnwrap(fixture.session.currentSessionId)
        let backgroundDate = fixture.clock.now

        fixture.session.applicationDidEnterBackground()
        fixture.clock.advance(by: 901)
        fixture.session.refreshSession()

        XCTAssertNil(fixture.session.currentSessionId)
        XCTAssertEqual(fixture.model.sessions.count, 1)

        let closed = try XCTUnwrap(fixture.model.sessions.first)
        XCTAssertEqual(closed.id, sessionId)
        XCTAssertEqual(closed.closed, true)
        XCTAssertEqual(closed.end, backgroundDate.addingTimeInterval(900))
        XCTAssertEqual(fixture.session.sessionId(for: backgroundDate), sessionId)
        XCTAssertNil(fixture.session.sessionId(for: backgroundDate.addingTimeInterval(900.001)))
    }

    func testEndedSessionLateTelemetryReleasesItsStart() throws {
        let fixture = makeFixture(activity: .active)
        fixture.session.testSessionTimeout = 900
        let configuration = try ConfigurationTestBuilder.buildDefault()

        // The agent builder links and activates the session, and the new session holds its start
        let agent = try AgentTestBuilder.build(with: configuration, session: fixture.session)
        let eventManager = try MockEventManager(with: configuration, agent: agent)
        agent.eventManager = eventManager

        // The session holds only an unowned reference to its agent
        addTeardownBlock {
            _ = agent
        }

        let endedId = try XCTUnwrap(fixture.session.currentSessionId)

        // The background timeout ends the session with no replacement
        fixture.session.applicationDidEnterBackground()
        fixture.clock.advance(by: 901)
        fixture.session.refreshSession()
        XCTAssertNil(fixture.session.currentSessionId)

        // A late span of the ended session still releases the start it holds
        let sent = expectation(description: "session.start sent")
        eventManager.sentEventHandler = { event in
            if event.name == "session.start" {
                sent.fulfill()
            }
        }
        fixture.session.trackAcceptedTelemetry(forSessionId: endedId)
        wait(for: [sent], timeout: 10)

        let event = try XCTUnwrap(eventManager.sentEvents.first { $0.name == "session.start" })
        XCTAssertEqual(event.sessionId, endedId)
    }

    /// In foreground-aware mode, a session that reaches its maximum length in the background ends with
    /// no replacement, at the length limit; the next session starts when the app becomes active.
    func testMaxLengthInBackgroundNoReplacement() throws {
        let center = NotificationCenter()
        let fixture = makeFixture(activity: .active, notificationCenter: center)
        fixture.session.testMaxSessionLength = 1_000
        fixture.session.testSessionTimeout = 900
        fixture.session.activate()
        let start = try XCTUnwrap(fixture.session.currentSessionStart)
        let resets = observeResets(of: fixture.session, in: center)
        defer { resets.stop() }

        fixture.clock.advance(by: 500)
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        fixture.clock.advance(by: 501)
        fixture.session.refreshSession()

        XCTAssertNil(fixture.session.currentSessionId)
        XCTAssertEqual(fixture.model.sessions.map(\.id), ["session-1"])
        XCTAssertEqual(fixture.model.sessions.first?.end, start.addingTimeInterval(1_000))
        XCTAssertEqual(resets.events, ["will:session-1 current:session-1", "did:nil previous:session-1 current:nil"])

        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)

        XCTAssertEqual(fixture.session.currentSessionId, "session-2")
        XCTAssertEqual(
            resets.events,
            [
                "will:session-1 current:session-1",
                "did:nil previous:session-1 current:nil",
                "did:session-2 current:session-2"
            ]
        )
    }

    func testActivationDuringExpiryWaitsForWillResetAndStartsUnlinkedSession() throws {
        let center = NotificationCenter()
        let fixture = makeFixture(activity: .active, notificationCenter: center)
        fixture.session.testSessionTimeout = 900
        fixture.session.activate()
        let oldId = try XCTUnwrap(fixture.session.currentSessionId)
        let resets = observeResets(of: fixture.session, in: center)
        defer { resets.stop() }

        let observer = center.addObserver(
            forName: DefaultSession.sessionWillResetNotification,
            object: nil,
            queue: nil
        ) { _ in
            XCTAssertEqual(fixture.session.currentSessionId, oldId)
            fixture.activity.value = .active
            center.post(name: UIApplication.didBecomeActiveNotification, object: nil)

            XCTAssertEqual(fixture.session.currentSessionId, oldId)
            XCTAssertFalse(resets.events.contains { $0.hasPrefix("did:") })
        }
        defer { center.removeObserver(observer) }

        fixture.activity.value = .background
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        fixture.clock.advance(by: 901)
        fixture.session.refreshSession()

        XCTAssertEqual(oldId, "session-1")
        XCTAssertEqual(fixture.session.currentSessionId, "session-2")
        XCTAssertEqual(fixture.model.sessions.map(\.id), ["session-1", "session-2"])
        XCTAssertEqual(
            resets.events,
            [
                "will:session-1 current:session-1",
                "did:nil previous:session-1 current:nil",
                "did:session-2 current:session-2"
            ]
        )

        let oldSession = try XCTUnwrap(fixture.model.sessions.first)
        XCTAssertEqual(oldSession.end, oldSession.start.addingTimeInterval(900))
        XCTAssertNil(try fixture.session.sessionId(for: XCTUnwrap(oldSession.end?.addingTimeInterval(0.001))))
    }

    func testWillEnterAfterTimeoutClosesSession() throws {
        let center = NotificationCenter()
        let fixture = makeFixture(activity: .active, notificationCenter: center)
        fixture.session.testSessionTimeout = 900
        fixture.session.activate()
        let backgroundDate = fixture.clock.now

        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        fixture.clock.advance(by: 901)
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)

        XCTAssertNil(fixture.session.currentSessionId)
        let closed = try XCTUnwrap(fixture.model.sessions.first)
        XCTAssertEqual(closed.id, "session-1")
        XCTAssertEqual(closed.end, backgroundDate.addingTimeInterval(900))

        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)

        XCTAssertEqual(fixture.session.currentSessionId, "session-2")
    }

    func testWillEnterForegroundInGraceKeepsSession() {
        let center = NotificationCenter()
        let fixture = makeFixture(activity: .active, notificationCenter: center)
        fixture.session.testSessionTimeout = 900
        fixture.session.activate()

        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        fixture.clock.advance(by: 600)
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)

        XCTAssertEqual(fixture.session.currentSessionId, "session-1")
        XCTAssertEqual(fixture.model.sessions.count, 1)
        XCTAssertNil(fixture.model.sessions.first?.end)
    }

    func testCompatRotatesAfterBackgroundTimeout() {
        let fixture = makeFixture(
            activity: .inactive,
            allowBackgroundSessionCreation: true
        )
        fixture.session.testSessionTimeout = 900
        fixture.session.activate()

        fixture.session.applicationDidEnterBackground()
        fixture.clock.advance(by: 901)
        fixture.session.applicationWillEnterForeground()

        XCTAssertEqual(fixture.session.currentSessionId, "session-2")
        XCTAssertEqual(fixture.model.sessions.count, 2)

        fixture.session.applicationDidBecomeActive()

        XCTAssertEqual(fixture.session.currentSessionId, "session-2")
    }

    func testTerminationKeepsCurrentStoresEnd() throws {
        let center = NotificationCenter()
        let fixture = makeFixture(activity: .active, notificationCenter: center)
        fixture.session.activate()
        var transitions: [SessionTransition] = []
        let observer = center.addObserver(
            forName: DefaultSession.sessionTransitionNotification,
            object: nil,
            queue: nil
        ) { notification in
            if let transition = notification.object as? SessionTransition {
                transitions.append(transition)
            }
        }
        defer { center.removeObserver(observer) }

        fixture.clock.advance(by: 30)
        center.post(name: UIApplication.willTerminateNotification, object: nil)

        XCTAssertEqual(fixture.session.currentSessionId, "session-1")
        let stored = try XCTUnwrap(fixture.model.sessions.first)
        XCTAssertEqual(stored.closed, true)
        XCTAssertEqual(stored.end, fixture.clock.now)
        XCTAssertTrue(transitions.isEmpty)
    }

    /// A deadline call that runs after termination, with the maximum length passed, neither rotates
    /// nor ends the session, and schedules no further deadline.
    func testTerminationThenDeadlineNoChange() {
        for allowBackgroundSessionCreation in [false, true] {
            let mode = allowBackgroundSessionCreation ? "compatibility mode" : "foreground-aware mode"
            let center = NotificationCenter()
            let scheduler = ManualDeadlineScheduler()
            let fixture = makeFixture(
                activity: .active,
                allowBackgroundSessionCreation: allowBackgroundSessionCreation,
                notificationCenter: center,
                scheduler: scheduler
            )
            fixture.session.testMaxSessionLength = 14_400
            fixture.session.activate()
            let resets = observeResets(of: fixture.session, in: center)
            defer { resets.stop() }

            center.post(name: UIApplication.willTerminateNotification, object: nil)

            XCTAssertTrue(fixture.session.synchronized { fixture.session.isTerminating }, mode)

            fixture.clock.advance(by: 14_401)
            fixture.session.deadlineDidPass()

            XCTAssertEqual(fixture.session.currentSessionId, "session-1", mode)
            XCTAssertEqual(fixture.model.sessions.map(\.id), ["session-1"], mode)
            XCTAssertTrue(scheduler.pendingDeadlines.isEmpty, mode)
            XCTAssertTrue(resets.events.isEmpty, mode)
        }
    }

    func testResetNotifsBracketTimeout() {
        let center = NotificationCenter()
        let fixture = makeFixture(activity: .active, notificationCenter: center)
        fixture.session.testSessionTimeout = 900
        fixture.session.activate()
        let resets = observeResets(of: fixture.session, in: center)
        defer { resets.stop() }

        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        fixture.clock.advance(by: 901)
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)

        XCTAssertEqual(resets.events, ["will:session-1 current:session-1", "did:nil previous:session-1 current:nil"])

        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        center.post(name: UIApplication.willTerminateNotification, object: nil)

        XCTAssertEqual(
            resets.events,
            [
                "will:session-1 current:session-1",
                "did:nil previous:session-1 current:nil",
                "did:session-2 current:session-2"
            ]
        )
    }

    func testRotationWillResetWhileClosingCurrent() {
        let center = NotificationCenter()
        let fixture = makeFixture(activity: .active, notificationCenter: center)
        fixture.session.testMaxSessionLength = 14_400
        fixture.session.activate()
        let resets = observeResets(of: fixture.session, in: center)
        defer { resets.stop() }

        fixture.clock.advance(by: 14_401)
        fixture.session.refreshSession()

        XCTAssertEqual(
            resets.events,
            ["will:session-1 current:session-1", "did:session-2 previous:session-1 current:session-2"]
        )
    }

    func testFirstSessionOfProcessPostsDidReset() {
        let center = NotificationCenter()
        let fixture = makeFixture(activity: .inactive, notificationCenter: center)
        let resets = observeResets(of: fixture.session, in: center)
        defer { resets.stop() }

        fixture.session.activate()
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)

        XCTAssertEqual(fixture.session.currentSessionId, "session-1")
        XCTAssertEqual(resets.events, ["did:session-1 current:session-1"])
    }


    // MARK: - Background grace period

    /// Repeated `didEnterBackground` posts must not push the grace period forward.
    ///
    /// The grace period is measured from the first entry, so a return at 901 seconds expires the
    /// session even though the most recent entry was only 301 seconds earlier.
    func testRepeatedBackgroundNoExtraGrace() {
        let fixture = makeFixture(activity: .active)
        fixture.session.testSessionTimeout = 900
        fixture.session.activate()
        let originalId = fixture.session.currentSessionId

        fixture.session.applicationDidEnterBackground()
        fixture.clock.advance(by: 300)
        fixture.session.applicationDidEnterBackground()
        fixture.clock.advance(by: 300)
        fixture.session.applicationDidEnterBackground()

        fixture.clock.advance(by: 301)
        fixture.session.applicationDidBecomeActive()

        XCTAssertEqual(originalId, "session-1")
        XCTAssertEqual(fixture.session.currentSessionId, "session-2")
    }

    func testForegroundReturnInGraceKeepsSession() {
        let fixture = makeFixture(activity: .active)
        fixture.session.testSessionTimeout = 900
        fixture.session.activate()
        let originalId = fixture.session.currentSessionId

        fixture.session.applicationDidEnterBackground()
        fixture.clock.advance(by: 100)
        fixture.session.applicationDidBecomeActive()

        XCTAssertEqual(fixture.session.currentSessionId, originalId)
    }
}
