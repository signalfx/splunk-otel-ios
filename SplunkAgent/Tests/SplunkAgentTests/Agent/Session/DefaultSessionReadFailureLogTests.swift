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

final class DefaultSessionReadFailureLogTests: XCTestCase {

    // MARK: - Tests

    func testStoredSessionsReadFailureIsLoggedOnce() throws {
        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: "readFailureLogTest")

        // Data that is not a session array, stored under the sessions key
        try storage.update("not a session history", forKey: UserDefaultsStorageTestBuilder.defaultKey)

        let session = DefaultSession(
            sessionsModel: SessionsModel(storage: storage),
            notificationCenter: NotificationCenter(),
            applicationActivity: { .inactive },
            scheduleDeadline: { _, _ in nil }
        )

        let message = try XCTUnwrap(session.logStoredSessionsReadFailure())
        XCTAssertTrue(message.contains("Could not decode stored sessions"))
        XCTAssertNil(session.logStoredSessionsReadFailure())
    }
}
