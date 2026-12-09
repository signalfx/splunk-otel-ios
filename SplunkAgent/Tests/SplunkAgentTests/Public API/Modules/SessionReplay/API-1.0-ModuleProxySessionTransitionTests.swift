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
/// stops it at a session end, cuts the data chunk at a rotation, and restarts a requested recording at the
/// creation after a session end.
final class SessionReplayProxySessionTransitionTests: XCTestCase {

    // MARK: - Tests

    func testRecordingWaitsForSessionAndResumesAcrossGaps() {
        // A spy, not the shared module: whether the shared module records depends on earlier tests,
        // and the stop at a session end is made only while the module records.
        let module = RecordingControlSpy()
        defer { withExtendedLifetime(module) {} }
        var hasSession = false
        let proxy = SessionReplayTestBuilder.buildDefault(recordingControl: module) { hasSession }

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

    /// The creation after a session end stops the recording the module resumed without a session,
    /// then starts the requested recording, instead of cutting the chunk.
    ///
    /// After a session ends in the background, the module resumes by itself when the app returns to
    /// the foreground, before the next session exists.
    func testCreationAfterSessionEndRestartsResumedRecording() {
        let module = RecordingControlSpy()
        defer { withExtendedLifetime(module) {} }
        var hasSession = true
        let proxy = SessionReplayTestBuilder.buildDefault(recordingControl: module) { hasSession }
        _ = proxy.start()

        hasSession = false
        Self.post(.ended("first"))
        module.resumeRecordingByItself()

        hasSession = true
        Self.post(.created("second"))

        XCTAssertEqual(module.kinds, [.start, .stop, .stop, .start], "The resumed recording was not stopped before the start.")
        XCTAssertEqual(proxy.cutOperationsCount, 0, "The held start cut the chunk.")
        XCTAssertEqual(proxy.startOperationsCount, 2)
        XCTAssertEqual(proxy.stopOperationsCount, 2)
        XCTAssertTrue(module.isRecording)

        _ = proxy.stop()
    }

    /// A held start after a session end only starts the module when the module did not resume by itself.
    func testCreationAfterSessionEndStartsWhenModuleDidNotResume() {
        let module = RecordingControlSpy()
        defer { withExtendedLifetime(module) {} }
        var hasSession = true
        let proxy = SessionReplayTestBuilder.buildDefault(recordingControl: module) { hasSession }
        _ = proxy.start()

        hasSession = false
        Self.post(.ended("first"))

        hasSession = true
        Self.post(.created("second"))

        XCTAssertEqual(module.kinds, [.start, .stop, .start], "The held start stopped a module that did not record.")
        XCTAssertTrue(module.isRecording)

        _ = proxy.stop()
    }

    /// The creation after a session end stops a recording the module resumed when the app asked to stop
    /// during the gap.
    func testCreationAfterSessionEndStopsResumedRecordingNotRequested() {
        let module = RecordingControlSpy()
        defer { withExtendedLifetime(module) {} }
        var hasSession = true
        let proxy = SessionReplayTestBuilder.buildDefault(recordingControl: module) { hasSession }
        _ = proxy.start()

        hasSession = false
        Self.post(.ended("first"))
        _ = proxy.stop()
        module.resumeRecordingByItself()

        hasSession = true
        Self.post(.created("second"))

        XCTAssertEqual(module.kinds, [.start, .stop, .stop, .stop], "The creation did not stop the resumed recording.")
        XCTAssertFalse(module.isRecording, "The module records although the app asked to stop.")
        XCTAssertFalse(proxy.isStartHeld)

        Self.post(.created("second"))
        XCTAssertEqual(module.kinds.count, 4, "A repeated creation called the module again.")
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


    /// With no other thread calling the module, the session end stops it on the main thread, where the
    /// session posts the end.
    func testSessionEndAfterOffMainStartStopsModuleOnMain() {
        let module = RecordingControlSpy()
        defer { withExtendedLifetime(module) {} }
        let hasSession = LockedValue(true)
        let proxy = SessionReplayTestBuilder.buildDefault(recordingControl: module) { hasSession.value }

        QueueTurns.onOwnQueueBlockingCaller {
            _ = proxy.start()
        }

        hasSession.value = false
        Self.post(.ended("session-a"))

        XCTAssertEqual(module.kinds, [.start, .stop], "The session end did not stop the module.")
        XCTAssertEqual(module.calls.map(\.isMainThread), [false, true], "The session end did not stop the module on the main thread.")
        XCTAssertTrue(proxy.isStartHeld, "The next session creation does not restart the requested recording.")

        _ = proxy.stop()
    }


    // MARK: - Test support

    private static func post(_ transition: SessionTransition) {
        NotificationCenter.default.post(name: DefaultSession.sessionTransitionNotification, object: transition)
    }
}
