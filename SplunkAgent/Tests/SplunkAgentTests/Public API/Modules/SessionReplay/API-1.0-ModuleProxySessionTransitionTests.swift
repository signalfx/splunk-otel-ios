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

/// Follows the creation and end of agent sessions.
///
/// The proxy holds a start request until a session exists, stops the module at a session end, and restarts
/// a requested recording at the next session creation. The module controls its own chunk boundaries.
final class SessionReplayProxySessionTransitionTests: XCTestCase {

    // MARK: - Tests

    func testHeldRecordingResumesAcrossSessionGaps() {
        // A spy, not the shared module: whether the shared module records depends on earlier tests,
        // and the stop at a session end is made only while the module records.
        let module = RecordingControlSpy()
        defer { withExtendedLifetime(module) {} }
        let hasSession = LockedValue(false)
        let proxy = SessionReplayTestBuilder.buildDefault(recordingControl: module) { hasSession.value }

        _ = proxy.start()
        XCTAssertEqual(proxy.recording.snapshot.starts, 0)

        hasSession.value = true
        postSessionTransition(.created("first"))
        XCTAssertEqual(proxy.recording.snapshot.starts, 1)

        postSessionTransition(.rotated(previous: "first", current: "rotated"))
        postSessionTransition(.rotated(previous: nil, current: "unlinked"))
        XCTAssertEqual(module.kinds, [.start], "Rotation changed recording.")

        hasSession.value = false
        postSessionTransition(.ended("unlinked"))
        XCTAssertEqual(proxy.recording.snapshot.stops, 1)

        hasSession.value = true
        postSessionTransition(.created("second"))
        XCTAssertEqual(proxy.recording.snapshot.starts, 2)

        _ = proxy.stop()
        postSessionTransition(.ended("second"))
        postSessionTransition(.created("third"))
        XCTAssertEqual(proxy.recording.snapshot.starts, 2)
    }

    /// The creation after a session end stops the recording the module resumed without a session,
    /// then starts the requested recording.
    ///
    /// After a session ends in the background, the module resumes by itself when the app returns to
    /// the foreground, before the next session exists.
    func testNewSessionRestartsResumedRecording() {
        let module = RecordingControlSpy()
        defer { withExtendedLifetime(module) {} }
        let hasSession = LockedValue(true)
        let proxy = SessionReplayTestBuilder.buildDefault(recordingControl: module) { hasSession.value }
        _ = proxy.start()

        hasSession.value = false
        postSessionTransition(.ended("first"))
        module.resumeRecordingByItself()

        hasSession.value = true
        postSessionTransition(.created("second"))

        XCTAssertEqual(module.kinds, [.start, .stop, .stop, .start], "The resumed recording was not stopped before the start.")
        XCTAssertEqual(proxy.recording.snapshot.starts, 2)
        XCTAssertEqual(proxy.recording.snapshot.stops, 2)
        XCTAssertTrue(module.isRecording)

        _ = proxy.stop()
    }

    /// A held start after a session end only starts the module when the module did not resume by itself.
    func testNewSessionOnlyStartsStoppedModule() {
        let module = RecordingControlSpy()
        defer { withExtendedLifetime(module) {} }
        let hasSession = LockedValue(true)
        let proxy = SessionReplayTestBuilder.buildDefault(recordingControl: module) { hasSession.value }
        _ = proxy.start()

        hasSession.value = false
        postSessionTransition(.ended("first"))

        hasSession.value = true
        postSessionTransition(.created("second"))

        XCTAssertEqual(module.kinds, [.start, .stop, .start], "The held start stopped a module that did not record.")
        XCTAssertTrue(module.isRecording)

        _ = proxy.stop()
    }

    /// The creation after a session end stops a recording the module resumed when the app asked to stop
    /// during the gap.
    func testNewSessionStopsUnrequestedRecording() {
        let module = RecordingControlSpy()
        defer { withExtendedLifetime(module) {} }
        let hasSession = LockedValue(true)
        let proxy = SessionReplayTestBuilder.buildDefault(recordingControl: module) { hasSession.value }
        _ = proxy.start()

        hasSession.value = false
        postSessionTransition(.ended("first"))
        _ = proxy.stop()
        module.resumeRecordingByItself()

        hasSession.value = true
        postSessionTransition(.created("second"))

        XCTAssertEqual(module.kinds, [.start, .stop, .stop, .stop], "The creation did not stop the resumed recording.")
        XCTAssertFalse(module.isRecording, "The module records although the app asked to stop.")
        XCTAssertFalse(proxy.recording.snapshot.isStartHeld)

        postSessionTransition(.created("second"))
        XCTAssertEqual(module.kinds.count, 4, "A repeated creation called the module again.")
    }

    func testCreationKeepsActiveRecording() {
        let module = RecordingControlSpy()
        let proxy = SessionReplayTestBuilder.buildDefault(recordingControl: module) { true }
        _ = proxy.start()

        postSessionTransition(.created("first"))

        XCTAssertEqual(module.kinds, [.start], "Creation changed the recording that start() already began.")
        XCTAssertTrue(module.isRecording)

        _ = proxy.stop()
    }


    /// With no other thread calling the module, the session end stops it on the main thread, where the
    /// session posts the end.
    func testEndStopsOnMainAfterOffMainStart() throws {
        let module = RecordingControlSpy()
        defer { withExtendedLifetime(module) {} }
        let hasSession = LockedValue(true)
        let proxy = SessionReplayTestBuilder.buildDefault(recordingControl: module) { hasSession.value }

        try QueueTurns.waitForWorker { [recording = proxy.recording] in
            recording.start()
        }

        hasSession.value = false
        postSessionTransition(.ended("session-a"))

        XCTAssertEqual(module.kinds, [.start, .stop], "The session end did not stop the module.")
        XCTAssertEqual(module.calls.map(\.isMainThread), [false, true], "The session end did not stop the module on the main thread.")
        XCTAssertTrue(proxy.recording.snapshot.isStartHeld, "The next session creation does not restart the requested recording.")

        _ = proxy.stop()
    }


    @MainActor
    func testQueuedStartIsHeldBeforeEndNotification() async {
        let module = RecordingControlSpy()
        let hasSession = LockedValue(true)
        let proxy = SessionReplayTestBuilder.buildDefault(recordingControl: module) { hasSession.value }

        whileModuleStopIsInFlight(proxy.recording, module: module) {
            _ = proxy.start()
            // The live session can end before the main-thread notification reaches Replay.
            hasSession.value = false
        }
        await QueueTurns.mainQueueTurn()

        XCTAssertEqual(module.kinds, [.stop])
        XCTAssertTrue(proxy.recording.snapshot.isStartHeld)

        postSessionTransition(.ended("first"))
        hasSession.value = true
        postSessionTransition(.created("second"))

        XCTAssertEqual(module.kinds, [.stop, .start])
        XCTAssertFalse(proxy.recording.snapshot.isStartHeld)
    }

    @MainActor
    func testSessionGapReplacesQueuedStart() async {
        let module = RecordingControlSpy()
        let hasSession = LockedValue(true)
        let proxy = SessionReplayTestBuilder.buildDefault(recordingControl: module) { hasSession.value }

        whileModuleStopIsInFlight(proxy.recording, module: module) {
            _ = proxy.start()
            hasSession.value = false
            postSessionTransition(.ended("first"))
            hasSession.value = true
            postSessionTransition(.created("second"))
        }
        await QueueTurns.mainQueueTurn()

        XCTAssertEqual(module.kinds, [.stop, .start], "Only the start for the new session should run.")
        XCTAssertTrue(module.isRecording)
        XCTAssertFalse(proxy.recording.snapshot.isStartHeld)
    }

    @MainActor
    func testStopCancelsQueuedStartAcrossSessionGap() async {
        let module = RecordingControlSpy()
        let hasSession = LockedValue(true)
        let proxy = SessionReplayTestBuilder.buildDefault(recordingControl: module) { hasSession.value }

        whileModuleStopIsInFlight(proxy.recording, module: module) {
            _ = proxy.start()
            _ = proxy.stop()
            hasSession.value = false
        }
        await QueueTurns.mainQueueTurn()

        XCTAssertEqual(module.kinds, [.stop, .stop])
        XCTAssertFalse(proxy.recording.snapshot.isStartHeld)

        postSessionTransition(.ended("first"))
        hasSession.value = true
        postSessionTransition(.created("second"))

        XCTAssertEqual(module.kinds, [.stop, .stop])
        XCTAssertFalse(module.isRecording)
        XCTAssertFalse(proxy.recording.snapshot.isStartHeld)
    }


    func testTeardownRemovesObserversDuringTransition() {
        let module = RecordingControlSpy()
        let hasSession = LockedValue(false)
        var proxy: SplunkAgent.SessionReplay? = SessionReplayTestBuilder.buildDefault(recordingControl: module) { hasSession.value }
        let releasedProxy = { [weak proxy] in proxy }
        _ = proxy?.start()
        hasSession.value = true

        let entered = DispatchSemaphore(value: 0)
        let finish = DispatchSemaphore(value: 0)
        let completed = DispatchSemaphore(value: 0)
        module.onNextCall(.start) {
            entered.signal()
            _ = finish.wait(timeout: .now() + 5)
        }
        DispatchQueue.global()
            .async {
                postSessionTransition(.created("first"))
                completed.signal()
            }

        guard entered.wait(timeout: .now() + 5) == .success else {
            finish.signal()
            XCTFail("The transition did not reach the recording controller.")
            return
        }

        proxy = nil
        XCTAssertNil(releasedProxy())
        hasSession.value = false

        // A remaining observer would queue a stop behind the in-flight start.
        postSessionTransition(.ended("first"))

        finish.signal()
        XCTAssertEqual(completed.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(module.kinds, [.start])
    }


    // MARK: - Test support

    private func whileModuleStopIsInFlight(
        _ recording: SessionReplayRecording,
        module: RecordingControlSpy,
        _ work: () -> Void
    ) {
        let entered = DispatchSemaphore(value: 0)
        let finish = DispatchSemaphore(value: 0)
        let completed = DispatchSemaphore(value: 0)
        module.onNextCall(.stop) {
            entered.signal()
            _ = finish.wait(timeout: .now() + 5)
        }
        DispatchQueue.global()
            .async {
                recording.stop()
                completed.signal()
            }

        guard entered.wait(timeout: .now() + 5) == .success else {
            finish.signal()
            XCTFail("The module stop did not enter.")
            return
        }

        work()
        finish.signal()
        XCTAssertEqual(completed.wait(timeout: .now() + 5), .success)
    }
}
