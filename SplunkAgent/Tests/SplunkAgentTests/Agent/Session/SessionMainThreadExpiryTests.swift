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

/// The production deadline scheduler ends a session in foreground-aware mode at its background
/// timeout, on the main thread, with no replacement.
final class SessionMainThreadExpiryTests: XCTestCase {

    func testBackgroundTimeoutEndsSessionOnMain() throws {
        let center = NotificationCenter()
        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: UUID().uuidString)
        let model = SessionsModel(storage: storage)
        let session = DefaultSession(
            sessionsModel: model,
            notificationCenter: center,
            applicationActivity: { .active }
        )
        session.testSessionTimeout = 0.2

        let log = SessionLifecycleLog()
        let names = [
            ("will", DefaultSession.sessionWillResetNotification),
            ("did", DefaultSession.sessionDidResetNotification),
            ("transition", DefaultSession.sessionTransitionNotification)
        ]
        let observers = names.map { kind, name in
            center.addObserver(forName: name, object: nil, queue: nil) { notification in
                var entry = kind

                if case let .ended(id)? = notification.object as? SessionTransition {
                    entry = "ended:\(id)"
                }
                else if let id = notification.object as? String {
                    entry += ":\(id)"
                }

                log.append("\(entry) main:\(Thread.isMainThread)")
            }
        }
        defer { observers.forEach(center.removeObserver) }

        session.activate()
        let sessionId = try XCTUnwrap(session.currentSessionId)
        log.clear()

        let ended = expectation(
            forNotification: DefaultSession.sessionTransitionNotification,
            object: nil,
            notificationCenter: center
        ) { notification in
            if case .ended = notification.object as? SessionTransition {
                return true
            }

            return false
        }

        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        let backgroundDate = try XCTUnwrap(session.enterBackground)

        wait(for: [ended], timeout: 5)

        // The did-reset has no ID: the session ended without a replacement.
        XCTAssertEqual(log.entries, ["will:\(sessionId) main:true", "ended:\(sessionId) main:true", "did main:true"])
        XCTAssertNil(session.currentSessionId)
        XCTAssertEqual(model.sessions.map(\.id), [sessionId])
        XCTAssertEqual(model.sessions.first?.end, backgroundDate.addingTimeInterval(0.2))
    }
}
