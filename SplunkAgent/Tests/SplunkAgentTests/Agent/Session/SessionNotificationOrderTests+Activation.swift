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

extension SessionNotificationOrderTests {

    // MARK: - Off-main activation

    func testQueuedActivationAllowsDeallocation() {
        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: UUID().uuidString)
        let model = SessionsModel(storage: storage)
        var session: DefaultSession? = DefaultSession(
            sessionsModel: model,
            notificationCenter: NotificationCenter(),
            applicationActivity: { .active },
            scheduleDeadline: { _, _ in nil }
        )
        let sessionHasDeallocated = { [weak session] in session == nil }
        session?.activate(waitsForInstall: true)

        let worker = DispatchQueue(label: "session.activation.lifetime.test")
        let workerFinished = DispatchSemaphore(value: 0)
        worker.async { [session] in
            session?.startRefreshing()
        }
        // The first block has returned and released its capture before this marker runs.
        worker.async { workerFinished.signal() }
        guard workerFinished.wait(timeout: .now() + 5) == .success else {
            XCTFail("The worker did not finish starting session refreshes")
            return
        }

        session = nil
        XCTAssertTrue(sessionHasDeallocated())

        drainMainQueue()
        XCTAssertTrue(model.sessions.isEmpty)
    }

    func testQueuedActivationCapturesTimeAndScreen() throws {
        let fixture = try SessionLifecycleFixture(activity: .active)
        fixture.agent.runtimeAttributes.updateScreenName("Original")
        try startRefreshingOffMain(fixture.session)

        fixture.clock.advance(by: 30)
        let expectedStart = fixture.clock.now
        fixture.agent.runtimeAttributes.updateScreenName("Current")
        drainMainQueue()

        XCTAssertEqual(fixture.model.sessions.map(\.start), [expectedStart])
        XCTAssertEqual(fixture.session.pendingSessionStarts.map(\.screenName), ["Current"])
        XCTAssertEqual(
            fixture.log.entries,
            ["created:session-1", "held:session-1 previous:-", "did:session-1 current:session-1"]
        )
    }

    func testQueuedActivationReadsLatestActivity() throws {
        let fixture = try SessionLifecycleFixture(activity: .active)
        try startRefreshingOffMain(fixture.session)

        fixture.activity.value = .inactive
        drainMainQueue()
        XCTAssertNil(fixture.session.currentSessionId)

        fixture.becomeActive()
        XCTAssertEqual(fixture.model.sessions.map(\.id), ["session-1"])
    }

    func testCompetingActivationCreatesOneSession() throws {
        let fixture = try SessionLifecycleFixture(activity: .inactive)
        try startRefreshingOffMain(fixture.session)

        fixture.becomeActive()
        XCTAssertEqual(fixture.session.currentSessionId, "session-1")

        drainMainQueue()
        XCTAssertEqual(fixture.model.sessions.map(\.id), ["session-1"])
        XCTAssertEqual(
            fixture.log.entries,
            ["created:session-1", "held:session-1 previous:-", "did:session-1 current:session-1"]
        )
    }

    func testBackgroundEntryBlocksQueuedActivation() throws {
        let fixture = try SessionLifecycleFixture(activity: .active)
        try startRefreshingOffMain(fixture.session)

        fixture.enterBackground()
        // Even if the activity read reports active, the recorded background entry wins.
        fixture.activity.value = .active
        drainMainQueue()

        XCTAssertNil(fixture.session.currentSessionId)
        XCTAssertTrue(fixture.model.sessions.isEmpty)
        XCTAssertTrue(fixture.log.entries.isEmpty)
    }

    func testTerminationBlocksQueuedActivation() throws {
        let fixture = try SessionLifecycleFixture(activity: .active)
        try startRefreshingOffMain(fixture.session)

        fixture.terminate()
        drainMainQueue()

        XCTAssertNil(fixture.session.currentSessionId)
        XCTAssertTrue(fixture.model.sessions.isEmpty)
        XCTAssertTrue(fixture.log.entries.isEmpty)
    }
}
