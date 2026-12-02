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

    // MARK: - Session records

    /// Spans whose session ID is not 32 lowercase hexadecimal digits are dropped before export, so the
    /// default generator must produce that shape.
    func testDefaultSessionIdsAre32LowercaseHex() throws {
        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: UUID().uuidString)
        let session = DefaultSession(
            sessionsModel: SessionsModel(storage: storage),
            notificationCenter: NotificationCenter(),
            applicationActivity: { .active },
            scheduleDeadline: { _, _ in nil }
        )

        session.activate()
        let first = try XCTUnwrap(session.currentSessionId)
        session.rotateSession()
        let second = try XCTUnwrap(session.currentSessionId)

        for sessionId in [first, second] {
            XCTAssertNotNil(sessionId.range(of: "^[0-9a-f]{32}$", options: .regularExpression), sessionId)
        }
        XCTAssertNotEqual(first, second)
    }

    /// A session end written to the store is read back after a reload, so the next launch bounds the
    /// session by it.
    func testStoredEndIsReadBackFromTheStore() throws {
        let fixture = makeFixture(activity: .active)
        fixture.session.activate()
        fixture.clock.advance(by: 30)
        fixture.session.endSession()
        let end = fixture.clock.now

        let reloaded = SessionsModel(storage: fixture.model.storage)
        let stored = try XCTUnwrap(reloaded.sessions.first)

        XCTAssertEqual(reloaded.sessions.map(\.id), ["session-1"])
        XCTAssertEqual(stored.closed, true)
        XCTAssertEqual(stored.end, end)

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
}
