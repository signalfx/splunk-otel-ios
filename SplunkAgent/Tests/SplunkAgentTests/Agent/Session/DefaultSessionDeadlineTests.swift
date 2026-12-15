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

    // MARK: - Maximum length deadline

    func testForegroundRotatesAtMaxLengthDeadline() throws {
        let scheduler = ManualDeadlineScheduler()
        let fixture = makeFixture(activity: .active, scheduler: scheduler)
        fixture.session.testMaxSessionLength = 14_400
        fixture.session.activate()
        let firstStart = try XCTUnwrap(fixture.session.currentSessionStart)

        XCTAssertEqual(scheduler.pendingDeadlines, [firstStart.addingTimeInterval(14_400)])

        fixture.clock.advance(by: 14_401)
        scheduler.runDue(at: fixture.clock.now)

        XCTAssertEqual(fixture.session.currentSessionId, "session-2")
        XCTAssertEqual(fixture.model.sessions.first?.end, fixture.clock.now)
        XCTAssertEqual(scheduler.pendingDeadlines, [fixture.clock.now.addingTimeInterval(14_400)])
    }

    func testEarlyDeadlineCallKeepsSessionReschedules() throws {
        let scheduler = ManualDeadlineScheduler()
        let fixture = makeFixture(activity: .active, scheduler: scheduler)
        fixture.session.testMaxSessionLength = 14_400
        fixture.session.activate()
        let deadline = try XCTUnwrap(fixture.session.currentSessionStart).addingTimeInterval(14_400)

        fixture.clock.advance(by: 14_399.999)
        scheduler.runDue(at: deadline)

        XCTAssertEqual(fixture.session.currentSessionId, "session-1")
        let retry = fixture.clock.now.addingTimeInterval(DefaultSession.minimumDeadlineCallInterval)
        XCTAssertEqual(scheduler.pendingDeadlines, [retry])

        fixture.clock.advance(by: 1.1)
        scheduler.runDue(at: fixture.clock.now)

        XCTAssertEqual(fixture.session.currentSessionId, "session-2")
        XCTAssertEqual(fixture.session.sessionId(for: deadline.addingTimeInterval(1.05)), "session-1")
    }


    // MARK: - Background timeout deadline

    func testBackgroundSessionEndsAtTimeoutDeadline() {
        let center = NotificationCenter()
        let scheduler = ManualDeadlineScheduler()
        let fixture = makeFixture(activity: .active, notificationCenter: center, scheduler: scheduler)
        fixture.session.testSessionTimeout = 900
        fixture.session.activate()
        let backgroundDate = fixture.clock.now
        let resets = observeResets(of: fixture.session, in: center)
        defer { resets.stop() }

        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)

        XCTAssertEqual(scheduler.pendingDeadlines, [backgroundDate.addingTimeInterval(900)])

        fixture.clock.advance(by: 901)
        scheduler.runDue(at: fixture.clock.now)

        XCTAssertNil(fixture.session.currentSessionId)
        XCTAssertEqual(fixture.model.sessions.map(\.id), ["session-1"])
        XCTAssertEqual(fixture.model.sessions.first?.end, backgroundDate.addingTimeInterval(900))
        XCTAssertEqual(resets.events, ["will:session-1 current:session-1", "did:nil previous:session-1 current:nil"])
        XCTAssertTrue(scheduler.pendingDeadlines.isEmpty)
    }

    func testReturnBeforeTimeoutCancelsDeadline() throws {
        let center = NotificationCenter()
        let scheduler = ManualDeadlineScheduler()
        let fixture = makeFixture(activity: .active, notificationCenter: center, scheduler: scheduler)
        fixture.session.testSessionTimeout = 900
        fixture.session.testMaxSessionLength = 14_400
        fixture.session.activate()
        let start = try XCTUnwrap(fixture.session.currentSessionStart)

        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        fixture.clock.advance(by: 600)
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)

        XCTAssertEqual(scheduler.pendingDeadlines, [start.addingTimeInterval(14_400)])

        fixture.clock.advance(by: 400)
        scheduler.runDue(at: fixture.clock.now)

        XCTAssertEqual(fixture.session.currentSessionId, "session-1")
    }

    /// In compatibility mode, the session created by a background-timeout rotation has no background
    /// timeout until the next background entry, as before `allowBackgroundSessionCreation` existed.
    func testCompatTimeoutRotationLastsUntilMaxLength() throws {
        let scheduler = ManualDeadlineScheduler()
        let fixture = makeFixture(
            activity: .background,
            allowBackgroundSessionCreation: true,
            scheduler: scheduler
        )
        fixture.session.testSessionTimeout = 900
        fixture.session.testMaxSessionLength = 14_400
        fixture.session.activate()
        fixture.session.applicationDidEnterBackground()

        fixture.clock.advance(by: 901)
        scheduler.runDue(at: fixture.clock.now)

        XCTAssertEqual(fixture.session.currentSessionId, "session-2")
        let secondStart = try XCTUnwrap(fixture.session.currentSessionStart)
        XCTAssertEqual(scheduler.pendingDeadlines, [secondStart.addingTimeInterval(14_400)])

        fixture.clock.advance(by: 3_600)
        fixture.session.applicationWillEnterForeground()
        fixture.session.applicationDidBecomeActive()
        fixture.session.applicationDidEnterBackground()

        XCTAssertEqual(fixture.session.currentSessionId, "session-2")
        XCTAssertEqual(scheduler.pendingDeadlines, [fixture.clock.now.addingTimeInterval(900)])
    }

    /// In compatibility mode, a rotation at the maximum length in the background gives the new
    /// session its own background timeout, measured from the rotation.
    func testCompatBackgroundRotationRestartsDeadline() {
        let scheduler = ManualDeadlineScheduler()
        let fixture = makeFixture(
            activity: .active,
            allowBackgroundSessionCreation: true,
            scheduler: scheduler
        )
        fixture.session.testSessionTimeout = 900
        fixture.session.testMaxSessionLength = 14_400
        fixture.session.activate()

        fixture.clock.advance(by: 14_000)
        fixture.session.applicationDidEnterBackground()
        fixture.clock.advance(by: 401)
        scheduler.runDue(at: fixture.clock.now)

        XCTAssertEqual(fixture.session.currentSessionId, "session-2")
        XCTAssertEqual(scheduler.pendingDeadlines, [fixture.clock.now.addingTimeInterval(900)])
    }

    func testEndedSessionHasNoDeadline() {
        let scheduler = ManualDeadlineScheduler()
        let fixture = makeFixture(activity: .active, scheduler: scheduler)
        fixture.session.activate()

        fixture.session.endSession()

        XCTAssertTrue(scheduler.pendingDeadlines.isEmpty)
    }


    // MARK: - Main queue scheduling

    /// The deadline call must not depend on the run loop of the thread that created the session.
    func testDeadlineRunsOnMainForOffMainSession() {
        let center = NotificationCenter()
        let storageName = UUID().uuidString
        let willResetOnMain = expectation(
            forNotification: DefaultSession.sessionWillResetNotification,
            object: nil,
            notificationCenter: center
        ) { _ in
            XCTAssertTrue(Thread.isMainThread)
            return true
        }
        let rotated = expectation(
            forNotification: DefaultSession.sessionTransitionNotification,
            object: nil,
            notificationCenter: center
        ) { notification in
            guard case .rotated = notification.object as? SessionTransition else {
                return false
            }

            return true
        }
        let didResets = LockedValue<[(object: String?, onMain: Bool)]>([])
        let didResetObserver = observeDidResets(in: center, recording: didResets)
        defer { center.removeObserver(didResetObserver) }

        let created = expectation(description: "session created off the main thread")
        let releaseSession = DispatchSemaphore(value: 0)
        defer { releaseSession.signal() }
        DispatchQueue.global()
            .async {
                let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: storageName)
                let offMainSession = DefaultSession(
                    sessionsModel: SessionsModel(storage: storage),
                    allowBackgroundSessionCreation: true,
                    idGenerator: TestIdGenerator().make,
                    notificationCenter: center,
                    applicationActivity: { .unknown }
                )
                offMainSession.testMaxSessionLength = 0.2
                offMainSession.activate()
                created.fulfill()
                withExtendedLifetime(offMainSession) {
                    _ = releaseSession.wait(timeout: .now() + 10)
                }
            }

        wait(for: [created, willResetOnMain, rotated], timeout: 5)

        // The rotated session has its own deadline, so a slow run can post a third did-reset.
        let entries = didResets.value
        XCTAssertEqual(entries.prefix(2).map(\.object), ["session-1", "session-2"])
        XCTAssertTrue(entries.allSatisfy(\.onMain), "A did-reset was posted off the main thread.")
    }

    // MARK: - Helpers

    private func observeDidResets(
        in center: NotificationCenter,
        recording didResets: LockedValue<[(object: String?, onMain: Bool)]>
    ) -> NSObjectProtocol {
        center.addObserver(
            forName: DefaultSession.sessionDidResetNotification,
            object: nil,
            queue: nil
        ) { notification in
            // The append is a get then a set; the posts never overlap (creation first, rotation 0.2 s later on main).
            didResets.value.append((notification.object as? String, Thread.isMainThread))
        }
    }
}
