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


import UIKit
import XCTest

@testable import SplunkAgent

final class DefaultSessionBackgroundBookkeepingTests: XCTestCase {
    func testFirstActualEntryReplacesProvisionalLaunchMark() throws {
        let center = NotificationCenter()
        let session = makeSession(center: center, activity: { .background })
        session.activate(waitsForInstall: true)
        XCTAssertEqual(session.enterBackground, session.currentSessionStart)

        let beforeEntry = Date()
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        let actualEntry = try XCTUnwrap(session.enterBackground)
        XCTAssertGreaterThanOrEqual(actualEntry, beforeEntry)
        XCTAssertFalse(session.hasProvisionalBackgroundEntry)

        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertEqual(session.enterBackground, actualEntry)
    }

    func testForegroundBeforeLaunchStateReadSettlesExpiredStay() {
        let center = NotificationCenter()
        var stateRead: (() -> Void)?
        let session = makeSession(
            center: center,
            activity: {
                stateRead?()
                return .active
            }
        )
        session.testSessionTimeout = -1
        var first: String?
        stateRead = { [weak session] in
            first = session?.currentSessionId
            center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        }

        session.activate(waitsForInstall: true)
        session.startRefreshing()

        XCTAssertNotNil(first)
        XCTAssertNotEqual(session.currentSessionId, first)
    }

    func testDeferredExpiryPreservesLaterBackgroundEntry() throws {
        let center = NotificationCenter()
        let clock = DefaultSessionTests.TestClock(now: Date())
        var deadline: Date?
        let session = makeSession(
            center: center,
            clock: { clock.now },
            activity: { .active },
            schedule: { date, _ in
                deadline = date
                return nil
            }
        )
        session.activate(waitsForInstall: true)
        session.testSessionTimeout = 900
        let first = session.currentSessionId
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        clock.advance(by: 1_000)

        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        let laterEntry = try XCTUnwrap(session.enterBackground)
        session.startRefreshing()

        XCTAssertNotEqual(session.currentSessionId, first)
        XCTAssertEqual(session.enterBackground, laterEntry)
        XCTAssertEqual(deadline, laterEntry.addingTimeInterval(900))
    }

    func testExpiryPreservesEntryDuringWillReset() throws {
        let center = NotificationCenter()
        let clock = DefaultSessionTests.TestClock(now: Date())
        let session = makeSession(center: center, clock: { clock.now }, activity: { .active })
        session.activate(waitsForInstall: true)
        session.startRefreshing()
        session.testSessionTimeout = 900
        let first = session.currentSessionId
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        clock.advance(by: 1_000)

        let observer = center.addObserver(
            forName: DefaultSession.sessionWillResetNotification,
            object: nil,
            queue: nil
        ) { _ in
            center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        }
        defer { center.removeObserver(observer) }

        let beforeForeground = clock.now
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)

        XCTAssertNotEqual(session.currentSessionId, first)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(session.enterBackground), beforeForeground)
    }

    func testStoppedSessionIgnoresStaleCallbackAndExpiredForeground() throws {
        let center = NotificationCenter()
        var scheduled: (() -> Void)?
        var scheduleCount = 0
        let session = makeSession(
            center: center,
            activity: { .active },
            schedule: { _, call in
                scheduled = call
                scheduleCount += 1
                return nil
            }
        )
        session.activate(waitsForInstall: true)
        session.startRefreshing()
        let callback = try XCTUnwrap(scheduled)
        let first = session.currentSessionId
        let initialCount = scheduleCount

        session.stopAutomaticRefresh()
        session.testSessionTimeout = -1
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        callback()

        XCTAssertEqual(session.currentSessionId, first)
        XCTAssertEqual(scheduleCount, initialCount)
    }

    func testBackgroundTimeoutRotationUsesCommitTimeAndHasNoPreviousId() throws {
        let fixture = try SessionLifecycleFixture(activity: .active, allowBackgroundSessionCreation: true)
        let session = fixture.session
        session.activate()
        let recorder = SessionResetRecorder(notificationCenter: fixture.center)
        let previousId = try XCTUnwrap(session.currentSessionId)
        fixture.enterBackground()
        fixture.clock.advance(by: 901)

        let duringWillReset = fixture.clock.now + 0.25
        let commit = duringWillReset + 0.25
        let observer = fixture.center.addObserver(
            forName: DefaultSession.sessionWillResetNotification,
            object: nil,
            queue: nil
        ) { _ in
            fixture.clock.advance(by: 0.25)
            XCTAssertEqual(session.currentSessionId, previousId)
            fixture.clock.advance(by: 0.25)
        }
        defer { fixture.center.removeObserver(observer) }
        session.refreshSession()

        let newId = try XCTUnwrap(session.currentSessionId)
        XCTAssertNotEqual(newId, previousId)
        XCTAssertEqual(session.currentSessionStart, commit)
        XCTAssertEqual(session.sessionId(for: duringWillReset), previousId)
        XCTAssertEqual(recorder.posts(naming: [previousId, newId]), [.willReset(previousId), .didReset(newId)])
    }


    private func makeSession(
        center: NotificationCenter,
        clock: @escaping () -> Date = Date.init,
        activity: @escaping () -> ApplicationActivity,
        schedule: @escaping (Date, @escaping () -> Void) -> SessionDeadlineCall? = { _, _ in nil }
    ) -> DefaultSession {
        DefaultSession(
            sessionsModel: SessionsModel(
                storage: UserDefaultsStorageTestBuilder.buildCleanStorage(named: UUID().uuidString)
            ),
            allowBackgroundSessionCreation: true,
            clock: clock,
            notificationCenter: center,
            applicationActivity: activity,
            scheduleDeadline: schedule
        )
    }
}
