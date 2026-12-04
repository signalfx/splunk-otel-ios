//
/*
Copyright 2025 Splunk Inc.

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
import XCTest

@testable import SplunkAgent

final class DefaultSessionTests: XCTestCase {

    // MARK: - Foreground-aware activation

    func testInactiveActivationNoSessionNoSideEffects() {
        let fixture = makeFixture(activity: .inactive)

        fixture.session.activate()

        XCTAssertNil(fixture.session.currentSessionId)
        XCTAssertNil(fixture.session.currentSessionItem)
        XCTAssertNil(fixture.session.currentSessionStart)
        XCTAssertNil(fixture.session.currentSessionLastActivity)
        XCTAssertNil(fixture.session.currentSessionSnapshot)
        XCTAssertTrue(fixture.model.sessions.isEmpty)
    }

    func testActiveActivationCreatesOneSession() throws {
        let fixture = makeFixture(activity: .active)

        fixture.session.activate()
        fixture.session.activate()

        XCTAssertEqual(fixture.session.currentSessionId, "session-1")
        XCTAssertEqual(fixture.model.sessions.map(\.id), ["session-1"])
        try assertValidCurrentSession(fixture.session)
    }

    func testDidBecomeActiveCreatesSessionOnce() {
        let center = NotificationCenter()
        let fixture = makeFixture(activity: .inactive, notificationCenter: center)
        fixture.session.activate()

        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        XCTAssertNil(fixture.session.currentSessionId)

        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)

        XCTAssertEqual(fixture.session.currentSessionId, "session-1")
        XCTAssertEqual(fixture.model.sessions.map(\.id), ["session-1"])
    }

    func testCompatCreatesSessionWhileInactive() {
        let fixture = makeFixture(
            activity: .inactive,
            allowBackgroundSessionCreation: true
        )

        fixture.session.activate()

        XCTAssertEqual(fixture.session.currentSessionId, "session-1")
    }

    func testActiveNotifBeforeActivationKept() {
        let fixture = makeFixture(activity: .inactive)

        fixture.session.applicationDidBecomeActive()
        fixture.session.activate()

        XCTAssertEqual(fixture.session.currentSessionId, "session-1")
    }

    func testActivateOffMainCreatesSessionOnMain() {
        let center = NotificationCenter()
        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: UUID().uuidString)
        let createdOnMainThread = LockedFlag()
        let session = DefaultSession(
            sessionsModel: SessionsModel(storage: storage),
            idGenerator: {
                createdOnMainThread.value = Thread.isMainThread
                return "session-1"
            },
            notificationCenter: center,
            applicationActivity: { .active },
            scheduleDeadline: { _, _ in nil }
        )
        let created = expectation(
            forNotification: DefaultSession.sessionTransitionNotification,
            object: nil,
            notificationCenter: center
        )

        let activated = expectation(description: "activated off the main thread")
        DispatchQueue.global()
            .async {
                session.activate()
                activated.fulfill()
            }

        wait(for: [activated, created], timeout: 5)

        XCTAssertEqual(session.currentSessionId, "session-1")
        XCTAssertEqual(createdOnMainThread.value, true)
    }


    // MARK: - Maximum duration and attribution

    func testMaximumDurationRotatesWhileActive() {
        let fixture = makeFixture(activity: .active)
        fixture.session.testMaxSessionLength = 14_400
        fixture.session.activate()

        fixture.clock.advance(by: 14_401)
        fixture.session.refreshSession()

        XCTAssertEqual(fixture.session.currentSessionId, "session-2")
        XCTAssertEqual(fixture.model.sessions.count, 2)
        XCTAssertEqual(fixture.model.sessions.first?.closed, true)
        XCTAssertEqual(fixture.model.sessions.first?.end, fixture.clock.now)
    }

    func testTimestampLookupHonorsClosedBoundary() throws {
        let fixture = makeFixture(activity: .active)
        fixture.session.activate()
        let item = try XCTUnwrap(fixture.session.currentSessionItem)

        fixture.clock.advance(by: 10)
        fixture.session.endSession()
        let end = fixture.clock.now

        XCTAssertEqual(fixture.session.sessionId(for: item.start), item.id)
        XCTAssertEqual(fixture.session.sessionId(for: end), item.id)
        XCTAssertNil(fixture.session.sessionId(for: end.addingTimeInterval(0.001)))
    }

    func testPersistedOpenSessionClosedNotCurrent() {
        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: #function)
        let model = SessionsModel(storage: storage)
        let start = Date().addingTimeInterval(-60)
        model.sessions = [SessionItem(id: "old-session", start: start)]
        model.sync()
        let clock = TestClock(now: Date())

        let session = DefaultSession(
            sessionsModel: model,
            clock: { clock.now },
            applicationActivity: { .inactive },
            scheduleDeadline: { _, _ in nil }
        )

        XCTAssertNil(session.currentSessionId)
        XCTAssertEqual(model.sessions.first?.closed, true)
        XCTAssertEqual(model.sessions.first?.end, clock.now)
        XCTAssertEqual(session.sessionId(for: start.addingTimeInterval(1)), "old-session")
        XCTAssertNil(session.sessionId(for: clock.now.addingTimeInterval(1)))
    }

    func testPersistedOpenSessionNoExceedMaxDuration() {
        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: #function)
        let model = SessionsModel(storage: storage)
        let start = Date().addingTimeInterval(-20_000)
        model.sessions = [SessionItem(id: "old-session", start: start)]
        model.sync()

        let session = DefaultSession(
            sessionsModel: model,
            clock: Date.init,
            applicationActivity: { .inactive },
            scheduleDeadline: { _, _ in nil }
        )

        XCTAssertNil(session.sessionId(for: start.addingTimeInterval(14_402)))
    }


    // MARK: - Activity and transitions

    func testLastActivityResetsOnRotation() throws {
        let fixture = makeFixture(activity: .active)
        fixture.session.activate()
        let firstStart = try XCTUnwrap(fixture.session.currentSessionStart)
        XCTAssertEqual(fixture.session.currentSessionLastActivity, firstStart)

        let activity = firstStart.addingTimeInterval(10)
        fixture.session.trackActivity(at: activity)
        fixture.session.rotateSession()

        XCTAssertNotEqual(fixture.session.currentSessionLastActivity, activity)
        XCTAssertEqual(fixture.session.currentSessionLastActivity, fixture.session.currentSessionStart)
    }

    func testCreatedEndedRotatedTransitionsDistinct() {
        let center = NotificationCenter()
        let fixture = makeFixture(
            activity: .active,
            notificationCenter: center
        )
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

        fixture.session.activate()
        fixture.session.rotateSession(previousSessionId: fixture.session.currentSessionId)
        fixture.session.endSession()

        XCTAssertEqual(
            transitions,
            [
                .created("session-1"),
                .rotated(previous: "session-1", current: "session-2"),
                .ended("session-2")
            ]
        )
    }
}


extension DefaultSessionTests {
    struct Fixture {
        let session: DefaultSession
        let model: SessionsModel
        let clock: TestClock
        let activity: TestActivity
    }

    final class TestActivity {
        var value: ApplicationActivity

        init(_ value: ApplicationActivity) {
            self.value = value
        }
    }

    final class TestClock {
        var now: Date

        init(now: Date) {
            self.now = now
        }

        func advance(by interval: TimeInterval) {
            now = now.addingTimeInterval(interval)
        }
    }

    final class TestIdGenerator {
        private var next = 0

        func make() -> String {
            next += 1
            return "session-\(next)"
        }
    }

    /// A flag that one thread sets and another reads.
    ///
    /// `@unchecked Sendable`: `lock` guards `storedValue`. Under Swift 6, a `Mutex` (once the
    /// minimum OS allows it) would remove the escape hatch.
    final class LockedFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var storedValue: Bool?

        var value: Bool? {
            get {
                lock.lock()
                defer { lock.unlock() }
                return storedValue
            }
            set {
                lock.lock()
                defer { lock.unlock() }
                storedValue = newValue
            }
        }
    }

    /// A counter that observers on several threads can increment.
    ///
    /// `@unchecked Sendable`: `lock` guards `storedValue`. Under Swift 6, a `Mutex` (once the
    /// minimum OS allows it) would remove the escape hatch.
    final class LockedCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var storedValue = 0

        var value: Int {
            lock.lock()
            defer { lock.unlock() }
            return storedValue
        }

        func increment() {
            lock.lock()
            defer { lock.unlock() }
            storedValue += 1
        }
    }

    func makeFixture(
        activity: ApplicationActivity,
        allowBackgroundSessionCreation: Bool = false,
        notificationCenter: NotificationCenter = NotificationCenter(),
        scheduler: ManualDeadlineScheduler? = nil
    ) -> Fixture {
        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: UUID().uuidString)
        let model = SessionsModel(storage: storage)
        let clock = TestClock(now: Date())
        let ids = TestIdGenerator()
        let currentActivity = TestActivity(activity)
        let session = DefaultSession(
            sessionsModel: model,
            allowBackgroundSessionCreation: allowBackgroundSessionCreation,
            clock: { clock.now },
            idGenerator: ids.make,
            notificationCenter: notificationCenter,
            applicationActivity: { currentActivity.value },
            scheduleDeadline: { deadline, call in
                scheduler?.schedule(at: deadline, run: call)
            }
        )

        return Fixture(session: session, model: model, clock: clock, activity: currentActivity)
    }

    /// Records reset notifications with the session that is current while each one is delivered.
    ///
    /// An event reads `"<kind>:<object> previous:<userInfo ID> current:<current ID>"`, with `nil` for a
    /// missing object or current session. The `previous:` part appears only if the notification
    /// carries a previous session ID.
    final class ResetRecorder {
        private(set) var events: [String] = []
        private var observers: [NSObjectProtocol] = []
        private let center: NotificationCenter

        init(session: DefaultSession, center: NotificationCenter) {
            self.center = center

            let names = [
                ("will", DefaultSession.sessionWillResetNotification),
                ("did", DefaultSession.sessionDidResetNotification)
            ]

            observers = names.map { kind, name in
                center.addObserver(forName: name, object: nil, queue: nil) { [weak self, weak session] notification in
                    let closingOrNew = notification.object as? String ?? "nil"
                    let previousId = notification.userInfo?[DefaultSession.previousSessionIdUserInfoKey] as? String
                    let previous = previousId.map { " previous:\($0)" } ?? ""
                    let current = session?.currentSessionId ?? "nil"
                    self?.events.append("\(kind):\(closingOrNew)\(previous) current:\(current)")
                }
            }
        }

        func stop() {
            observers.forEach(center.removeObserver)
            observers = []
        }
    }

    func observeResets(of session: DefaultSession, in center: NotificationCenter) -> ResetRecorder {
        ResetRecorder(session: session, center: center)
    }

    func assertValidCurrentSession(_ session: DefaultSession) throws {
        let item = try XCTUnwrap(session.currentSessionItem)
        XCTAssertEqual(item.id, session.currentSessionId)
        XCTAssertNil(item.closed)
        XCTAssertNil(item.end)
    }
}
