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

import XCTest

@testable import SplunkAgent

/// Session lookups by timestamp at the edges: dates outside any session and full timestamp precision.
final class DefaultSessionTimestampLookupTests: XCTestCase {

    // MARK: - Timestamp lookups

    /// A date that is not a finite time, or is far outside any session, belongs to no session.
    func testSessionIdForNonfiniteOrOutOfRangeDateIsNil() throws {
        let defaultSession = try DefaultSessionTestBuilder.build(named: "nonfiniteDateLookupTest")
        let dates = [
            Date(timeIntervalSince1970: .infinity),
            Date(timeIntervalSince1970: -.infinity),
            Date(timeIntervalSince1970: .nan),
            Date(timeIntervalSince1970: 1e16),
            Date(timeIntervalSince1970: -1e16)
        ]

        for date in dates {
            XCTAssertNil(defaultSession.sessionId(for: date), "Seconds since 1970: \(date.timeIntervalSince1970)")
        }
    }

    /// A time in the same millisecond as a session's start, but before it, belongs to the previous session.
    func testSessionIdKeepsFullPrecisionAtSessionStart() throws {
        let startMs = ((Date().timeIntervalSince1970 - 60) * 1_000).rounded(.down)
        let previous = SessionItem(
            id: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            start: Date(timeIntervalSince1970: (startMs - 60_000) / 1_000),
            closed: true
        )
        let next = SessionItem(
            id: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
            start: Date(timeIntervalSince1970: (startMs + 0.6) / 1_000),
            closed: true
        )
        let defaultSession = try DefaultSessionTestBuilder.build(named: "fullPrecisionLookupTest", storedSessions: [previous, next])

        XCTAssertEqual(defaultSession.sessionId(for: Date(timeIntervalSince1970: (startMs + 0.3) / 1_000)), previous.id)
        XCTAssertEqual(defaultSession.sessionId(for: Date(timeIntervalSince1970: (startMs + 0.9) / 1_000)), next.id)
    }
}
