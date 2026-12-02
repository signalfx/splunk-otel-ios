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

import CiscoSessionReplay
import SplunkCommon
import SplunkSessionReplayProxy
import XCTest

@testable import SplunkAgent

/// The Session Replay proxy follows the agent's session transitions: it starts the module only with a session,
/// stops it at a session end, and cuts the data chunk where a new session begins.
final class SessionReplayProxySessionTransitionTests: XCTestCase {

    // MARK: - Tests

    func testRecordingWaitsForSessionAndResumesAcrossGaps() {
        var hasSession = false
        let proxy = SessionReplayTestBuilder.buildDefault { hasSession }

        _ = proxy.start()
        XCTAssertEqual(proxy.startOperationsCount, 0)

        hasSession = true
        NotificationCenter.default.post(
            name: DefaultSession.sessionTransitionNotification,
            object: SessionTransition.created("first")
        )
        XCTAssertEqual(proxy.startOperationsCount, 1)

        NotificationCenter.default.post(
            name: DefaultSession.sessionTransitionNotification,
            object: SessionTransition.rotated(previous: "first", current: "rotated")
        )
        XCTAssertEqual(proxy.cutOperationsCount, 1)
        XCTAssertEqual(proxy.startOperationsCount, 1)
        XCTAssertEqual(proxy.stopOperationsCount, 0)

        hasSession = false
        NotificationCenter.default.post(
            name: DefaultSession.sessionTransitionNotification,
            object: SessionTransition.ended("rotated")
        )
        XCTAssertEqual(proxy.stopOperationsCount, 1)

        hasSession = true
        NotificationCenter.default.post(
            name: DefaultSession.sessionTransitionNotification,
            object: SessionTransition.created("second")
        )
        XCTAssertEqual(proxy.startOperationsCount, 2)

        _ = proxy.stop()
        NotificationCenter.default.post(
            name: DefaultSession.sessionTransitionNotification,
            object: SessionTransition.ended("second")
        )
        NotificationCenter.default.post(
            name: DefaultSession.sessionTransitionNotification,
            object: SessionTransition.created("third")
        )
        XCTAssertEqual(proxy.startOperationsCount, 2)
    }

    /// The creation after a session end cuts the chunk the recording module resumed without a session.
    ///
    /// After a session ends in the background, the module resumes by itself when the app returns to
    /// the foreground, before the next session exists.
    func testCreationAfterSessionEndCutsResumedChunk() {
        var hasSession = true
        let proxy = SessionReplayTestBuilder.buildDefault { hasSession }
        _ = proxy.start()

        hasSession = false
        NotificationCenter.default.post(
            name: DefaultSession.sessionTransitionNotification,
            object: SessionTransition.ended("first")
        )

        hasSession = true
        NotificationCenter.default.post(
            name: DefaultSession.sessionTransitionNotification,
            object: SessionTransition.created("second")
        )

        XCTAssertEqual(proxy.cutOperationsCount, 1, "The chunk that started before the new session was not cut.")
        XCTAssertEqual(proxy.startOperationsCount, 2)
        XCTAssertEqual(proxy.stopOperationsCount, 1)

        _ = proxy.stop()
    }

    /// A creation with no session end before it leaves the running chunk as it is.
    func testCreationWithoutAnEarlierEndDoesNotCut() {
        let proxy = SessionReplayTestBuilder.buildDefault { true }
        _ = proxy.start()

        NotificationCenter.default.post(
            name: DefaultSession.sessionTransitionNotification,
            object: SessionTransition.created("first")
        )

        XCTAssertEqual(proxy.cutOperationsCount, 0, "A chunk that started in this session was cut.")
        XCTAssertEqual(proxy.startOperationsCount, 1, "The creation of the session start() found started the module again.")

        _ = proxy.stop()
    }
}
