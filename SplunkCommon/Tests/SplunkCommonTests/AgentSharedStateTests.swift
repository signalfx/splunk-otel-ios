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

import Foundation
import XCTest

@_spi(SplunkInternal) @testable import SplunkCommon

final class AgentSharedStateTests: XCTestCase {

    /// A session that ends between two reads must not turn the ID into an empty string.
    func testCurrentSessionIdReadsSessionIdOnce() {
        let state = SequencedSharedState(sessionIds: ["0123456789abcdef0123456789abcdef", ""])

        XCTAssertEqual(state.currentSessionId, "0123456789abcdef0123456789abcdef")
        XCTAssertEqual(state.sessionIdReadCount, 1)
    }

    func testCurrentIdNilForEmptySessionId() {
        let state = StubSharedState(sessionId: "")

        XCTAssertNil(state.currentSessionId)
    }

    func testCurrentSessionIdReturnsSessionId() {
        let state = StubSharedState(sessionId: "0123456789abcdef0123456789abcdef")

        XCTAssertEqual(state.currentSessionId, "0123456789abcdef0123456789abcdef")
    }
}


private final class StubSharedState: AgentSharedState {
    let sessionId: String
    let agentVersion = "test"

    init(sessionId: String) {
        self.sessionId = sessionId
    }

    func applicationState(for _: Date) -> String? {
        nil
    }
}


/// Returns the given session IDs one per read, repeating the last one, and counts the reads.
///
/// `@unchecked Sendable`: `lock` guards the mutable state. Under Swift 6, a `Mutex` (once the
/// minimum OS allows it) would remove the escape hatch.
private final class SequencedSharedState: AgentSharedState, @unchecked Sendable {
    let agentVersion = "test"

    private let lock = NSLock()
    private var remainingIds: [String]
    private var readCount = 0

    var sessionId: String {
        lock.lock()
        defer { lock.unlock() }

        readCount += 1

        guard remainingIds.count > 1 else {
            return remainingIds.first ?? ""
        }

        return remainingIds.removeFirst()
    }

    var sessionIdReadCount: Int {
        lock.lock()
        defer { lock.unlock() }

        return readCount
    }

    init(sessionIds: [String]) {
        remainingIds = sessionIds
    }

    func applicationState(for _: Date) -> String? {
        nil
    }
}
