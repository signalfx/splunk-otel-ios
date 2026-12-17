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

/// Session limits while the app keeps running in the background.
///
/// The failure message says what is wrong and how earlier versions behave.
final class SessionLimitsBackgroundRunTests: XCTestCase {

    // MARK: - Compatibility-mode background run

    /// A 115-minute background run in compatibility mode gives one rotation and two sessions.
    ///
    /// As in earlier versions, the background-timeout rotation clears `enterBackground`, so the new
    /// session does not time out in the background and lasts until its 4-hour limit.
    func testCompatLongBackgroundRunRotatesOnce() {
        let center = NotificationCenter()
        let scheduler = ManualDeadlineScheduler()
        let clock = DefaultSessionTests.TestClock(now: Date())
        let session = makeSession(
            storage: UserDefaultsStorageTestBuilder.buildCleanStorage(named: UUID().uuidString),
            clock: clock,
            activity: .active,
            allowBackgroundSessionCreation: true,
            notificationCenter: center,
            scheduler: scheduler
        )
        session.testSessionTimeout = 900
        session.testMaxSessionLength = 14_400
        let transitions = TransitionRecorder(center: center)
        defer { transitions.stop() }

        session.activate()

        // The app enters the background at 10:00 and keeps running (audio, navigation, location),
        // so every deadline call runs on time. It returns at 11:55.
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        for _ in 0 ..< 115 * 60 {
            clock.advance(by: 1)
            scheduler.runDue(at: clock.now)
        }
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)

        let rotations = transitions.rotations
        XCTAssertEqual(
            rotations.count,
            1,
            """
            Compatibility mode, 115 minutes running in the background: \(rotations.count) rotations and \
            \(session.sessionsModel.sessions.count) sessions, one every 15 minutes, because each rotation \
            gives the new session its own background deadline. Earlier versions rotate once (2 sessions).
            """
        )
    }
}


extension SessionLimitsBackgroundRunTests {

    // MARK: - Test support

    private func makeSession(
        storage: KeyValueStorage,
        clock: DefaultSessionTests.TestClock,
        activity: ApplicationActivity,
        allowBackgroundSessionCreation: Bool = false,
        notificationCenter: NotificationCenter = NotificationCenter(),
        scheduler: ManualDeadlineScheduler? = nil
    ) -> DefaultSession {
        let ids = DefaultSessionTests.TestIdGenerator()

        return DefaultSession(
            sessionsModel: SessionsModel(storage: storage),
            allowBackgroundSessionCreation: allowBackgroundSessionCreation,
            clock: { clock.now },
            idGenerator: ids.make,
            notificationCenter: notificationCenter,
            applicationActivity: { activity },
            scheduleDeadline: { deadline, call in
                scheduler?.schedule(at: deadline, run: call)
            }
        )
    }

    /// Records session transitions posted on one notification center.
    final class TransitionRecorder {
        private(set) var events: [SessionTransition] = []
        private var observer: NSObjectProtocol?
        private let center: NotificationCenter

        var rotations: [SessionTransition] {
            events.filter { transition in
                if case .rotated = transition {
                    return true
                }

                return false
            }
        }

        init(center: NotificationCenter) {
            self.center = center
            observer = center.addObserver(
                forName: DefaultSession.sessionTransitionNotification,
                object: nil,
                queue: nil
            ) { [weak self] notification in
                if let transition = notification.object as? SessionTransition {
                    self?.events.append(transition)
                }
            }
        }

        func stop() {
            if let observer {
                center.removeObserver(observer)
            }
            observer = nil
        }
    }
}
