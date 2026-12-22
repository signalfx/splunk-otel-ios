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

/// Writes of the session list while an app observes `UserDefaults.didChangeNotification`.
final class DefaultSessionSaveTests: XCTestCase {

    /// A rotation writes the session list. `UserDefaults` posts `didChangeNotification` before that write returns,
    /// and an app observer that calls `sessionId(for:)` then must get an answer instead of a deadlock.
    func testRotationDoesNotDeadlockDefaultsObserverThatLooksUpSessionId() {
        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: "rotationSaveObserverTest")
        let session = DefaultSession(
            sessionsModel: SessionsModel(storage: storage),
            applicationActivity: { .active },
            scheduleDeadline: { _, _ in nil }
        )
        session.activate()
        let firstId = session.currentSessionId

        let observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: nil
        ) { _ in
            _ = session.sessionId(for: Date())
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        // On another thread, so a deadlock fails the test instead of stopping the test run
        let rotationReturned = expectation(description: "rotateSession() returned")
        DispatchQueue.global()
            .async {
                session.rotateSession()
                rotationReturned.fulfill()
            }

        wait(for: [rotationReturned], timeout: 5)
        XCTAssertNotNil(firstId)
        XCTAssertNotEqual(session.currentSessionId, firstId, "The session did not rotate.")
    }
}
