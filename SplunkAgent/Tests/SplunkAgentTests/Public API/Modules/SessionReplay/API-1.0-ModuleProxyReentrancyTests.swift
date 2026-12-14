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

/// Calls to the proxy made from inside a module call.
///
/// The module posts its status changes synchronously inside `start()` and `stop()`, so an app that
/// observes them can call the proxy from inside a module call. The proxy makes such a call right
/// after the module call in progress returns, on the same thread, and does not wait for itself.
///
/// A module call can also wait for the thread that handles the session's transitions, as an app's
/// status observer does with `DispatchQueue.main.sync`. A transition handled meanwhile leaves its
/// module calls to the thread that makes module calls, and returns.
///
/// Each test calls the proxy on another thread, so a hang fails the test instead of the test run.
/// A serial queue stands in for the main thread, where the session posts its transitions.
/// The proxy holds its recording control `unowned`, so each test keeps its spy alive until it ends.
final class SessionReplayProxyReentrancyTests: XCTestCase {

    // MARK: - Static constants

    private static let timeout: DispatchTimeInterval = .seconds(3)

    /// How long a module call waits for the main thread before it gives up.
    private static let waitForMain: DispatchTimeInterval = .seconds(1)


    // MARK: - Tests

    func testStopInsideStartRunsAfterStart() throws {
        let module = RecordingControlSpy()
        defer { withExtendedLifetime(module) {} }
        let proxy = SessionReplayTestBuilder.buildDefault(recordingControl: module) { true }
        module.onNextCall(.start) {
            _ = proxy.stop()
        }

        try runOffMain {
            _ = proxy.start()
        }

        XCTAssertEqual(module.kinds, [.start, .stop])
        XCTAssertFalse(module.isRecording)
        XCTAssertFalse(proxy.recordingRequested)
        XCTAssertEqual(module.overlaps, 0, "The re-entrant call ran inside the module call.")
        try assertProxyStillServesCalls(proxy, module: module)
    }

    func testStartInsideStopRunsAfterStop() throws {
        let module = RecordingControlSpy()
        defer { withExtendedLifetime(module) {} }
        let proxy = SessionReplayTestBuilder.buildDefault(recordingControl: module) { true }
        module.onNextCall(.stop) {
            _ = proxy.start()
        }

        try runOffMain {
            _ = proxy.stop()
        }

        XCTAssertEqual(module.kinds, [.stop, .start])
        XCTAssertTrue(module.isRecording)
        XCTAssertTrue(proxy.recordingRequested)
        XCTAssertEqual(module.overlaps, 0, "The re-entrant call ran inside the module call.")
        try assertProxyStillServesCalls(proxy, module: module)
    }

    func testStopInsideCutRunsAfterCut() throws {
        let module = RecordingControlSpy()
        defer { withExtendedLifetime(module) {} }
        let proxy = SessionReplayTestBuilder.buildDefault(recordingControl: module) { true }
        _ = proxy.start()
        module.onNextCall(.newDataChunk) {
            _ = proxy.stop()
        }

        try runOffMain {
            proxy.cutRecordingAtSessionRotation()
        }

        XCTAssertEqual(module.kinds, [.start, .newDataChunk, .stop])
        XCTAssertFalse(module.isRecording)
        XCTAssertEqual(module.overlaps, 0, "The re-entrant call ran inside the module call.")
        try assertProxyStillServesCalls(proxy, module: module)
    }

    func testStopInsideHeldStartRunsAfterRestart() throws {
        let module = RecordingControlSpy()
        defer { withExtendedLifetime(module) {} }
        let hasSession = LockedValue(true)
        let proxy = SessionReplayTestBuilder.buildDefault(recordingControl: module) { hasSession.value }
        _ = proxy.start()

        hasSession.value = false
        proxy.stopRecordingAtSessionEnd()
        module.resumeRecordingByItself()

        // The stop of the resumed recording posts a status change too.
        module.onNextCall(.stop) {
            _ = proxy.stop()
        }

        hasSession.value = true
        try runOffMain {
            proxy.recordNewSession()
        }

        // The held start was decided before the re-entrant stop, so it runs first, then the stop.
        XCTAssertEqual(module.kinds, [.start, .stop, .stop, .start, .stop])
        XCTAssertFalse(module.isRecording)
        XCTAssertFalse(proxy.isStartHeld)
        try assertProxyStillServesCalls(proxy, module: module)
    }


    // MARK: - Module call waiting for the transition thread

    /// A rotation handled on the main thread does not wait for a module call that waits for main.
    ///
    /// The module's start, called off the main thread, waits until the main thread has handled a
    /// rotation. The handler queues its cut and returns, and the cut runs after the start.
    ///
    /// The start waits with a timeout instead of `DispatchQueue.main.sync`, so a handler that waits
    /// for the start fails the test instead of hanging the test run.
    func testRotationOnMainWhileOffMainStartWaitsForMain() throws {
        let module = RecordingControlSpy()
        defer { withExtendedLifetime(module) {} }
        let proxy = SessionReplayTestBuilder.buildDefault(recordingControl: module) { true }

        let startIsCalling = DispatchSemaphore(value: 0)
        let mainHandledRotation = DispatchSemaphore(value: 0)
        let startSawHandledRotation = LockedValue(false)
        module.onNextCall(.start) {
            startIsCalling.signal()
            startSawHandledRotation.value = mainHandledRotation.wait(timeout: .now() + Self.waitForMain) == .success
        }

        let startReturned = DispatchSemaphore(value: 0)
        DispatchQueue.global()
            .async {
                _ = proxy.start()
                startReturned.signal()
            }

        XCTAssertEqual(startIsCalling.wait(timeout: .now() + Self.timeout), .success, "start() did not call the module.")
        NotificationCenter.default.post(
            name: DefaultSession.sessionTransitionNotification,
            object: SessionTransition.rotated(previous: "session-a", current: "session-b")
        )
        mainHandledRotation.signal()

        XCTAssertEqual(startReturned.wait(timeout: .now() + Self.timeout), .success, "start() did not return.")
        XCTAssertTrue(startSawHandledRotation.value, "The main thread waited for the module call in progress.")
        XCTAssertEqual(module.kinds, [.start, .newDataChunk], "The queued cut did not run after the start.")
        XCTAssertEqual(module.calls.map(\.isMainThread), [false, false], "The cut did not run on the thread of start().")
        XCTAssertEqual(module.overlaps, 0, "Two module calls ran at the same time.")
        try assertProxyStillServesCalls(proxy, module: module)
    }

    func testRotationWhileStartWaitsForHandlerThread() throws {
        let module = RecordingControlSpy()
        defer { withExtendedLifetime(module) {} }
        let proxy = SessionReplayTestBuilder.buildDefault(recordingControl: module) { true }

        try runWhileStartWaitsForHandlerThread(of: proxy, module: module) {
            proxy.cutRecordingAtSessionRotation()
        }

        XCTAssertEqual(module.kinds, [.start, .newDataChunk])
        try assertCallsMadeInOrder(by: proxy, module: module)
    }

    func testEndAndCreationWhileStartWaitsForHandlerThread() throws {
        let module = RecordingControlSpy()
        defer { withExtendedLifetime(module) {} }
        let hasSession = LockedValue(true)
        let proxy = SessionReplayTestBuilder.buildDefault(recordingControl: module) { hasSession.value }

        try runWhileStartWaitsForHandlerThread(of: proxy, module: module) {
            hasSession.value = false
            proxy.stopRecordingAtSessionEnd()
            hasSession.value = true
            proxy.recordNewSession()
        }

        // The creation queues a second stop, which is skipped: the stop at the end left the module stopped.
        XCTAssertEqual(module.kinds, [.start, .stop, .start])
        XCTAssertTrue(module.isRecording)
        XCTAssertFalse(proxy.isStartHeld)
        try assertCallsMadeInOrder(by: proxy, module: module)
    }


    // MARK: - App call on the main thread while another thread calls the module

    /// A `stop()` on the main thread does not wait for a module call that waits for the main thread.
    ///
    /// The module's start, called off the main thread, hops to the main thread and waits there for
    /// the app's `stop()`, as an app's status observer added with `queue: .main` makes the module's
    /// status post wait. The stop is queued and runs after the start, on the thread of `start()`.
    ///
    /// The hop waits with a timeout instead of `DispatchQueue.main.sync`, so a `stop()` that waits for
    /// the start fails the test instead of hanging the test run.
    func testMainStopWhileOffMainStartWaitsForMainDoesNotWait() throws {
        let module = RecordingControlSpy()
        defer { withExtendedLifetime(module) {} }
        let proxy = SessionReplayTestBuilder.buildDefault(recordingControl: module) { true }

        let mainStopReturned = DispatchSemaphore(value: 0)
        let startSawStopReturn = LockedValue(false)
        let callsWhenStopReturned = LockedValue(-1)
        module.onNextCall(.start) {
            DispatchQueue.main.async {
                _ = proxy.stop()
                callsWhenStopReturned.value = module.calls.count
                mainStopReturned.signal()
            }
            startSawStopReturn.value = mainStopReturned.wait(timeout: .now() + Self.waitForMain) == .success
        }

        let startReturned = expectation(description: "start() returned on the app thread")
        DispatchQueue.global()
            .async {
                _ = proxy.start()
                startReturned.fulfill()
            }

        // The main thread runs queued work while it waits here.
        wait(for: [startReturned], timeout: 5)

        XCTAssertTrue(startSawStopReturn.value, "stop() on the main thread waited for the module call in progress.")
        XCTAssertEqual(callsWhenStopReturned.value, 1, "stop() on the main thread did not return before its module call.")
        XCTAssertEqual(module.kinds, [.start, .stop], "The queued stop did not run after the start.")
        XCTAssertEqual(module.calls.map(\.isMainThread), [false, false], "The stop did not run on the thread of start().")
        XCTAssertEqual(module.overlaps, 0, "Two module calls ran at the same time.")
        XCTAssertFalse(proxy.recordingRequested)
        try assertProxyStillServesCalls(proxy, module: module)
    }

    /// `stop()` and `start()` on the main thread return before their module calls while another
    /// thread calls the module, and their calls still run there, in order, after its call.
    func testMainStopStartWhileOffMainCallReturnBeforeModuleCalls() throws {
        let module = RecordingControlSpy()
        defer { withExtendedLifetime(module) {} }
        let proxy = SessionReplayTestBuilder.buildDefault(recordingControl: module) { true }

        let startIsCalling = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        module.onNextCall(.start) {
            startIsCalling.signal()
            _ = release.wait(timeout: .now() + Self.waitForMain)
        }

        let startReturned = DispatchSemaphore(value: 0)
        DispatchQueue.global()
            .async {
                _ = proxy.start()
                startReturned.signal()
            }
        XCTAssertEqual(startIsCalling.wait(timeout: .now() + Self.timeout), .success, "start() did not call the module.")

        // The test runs on the main thread.
        _ = proxy.stop()
        _ = proxy.start()
        let kindsWhenMainCallsReturned = module.kinds
        release.signal()

        XCTAssertEqual(startReturned.wait(timeout: .now() + Self.timeout), .success, "start() did not return.")
        XCTAssertEqual(kindsWhenMainCallsReturned, [.start], "A main-thread call waited for the module call in progress.")
        XCTAssertEqual(module.kinds, [.start, .stop, .start], "The main-thread calls did not run in order after the start.")
        XCTAssertEqual(module.calls.map(\.isMainThread), [false, false, false], "A main-thread call did not run on the thread of start().")
        XCTAssertEqual(module.overlaps, 0, "Two module calls ran at the same time.")
        XCTAssertTrue(module.isRecording)
        XCTAssertTrue(proxy.recordingRequested)
        try assertProxyStillServesCalls(proxy, module: module)
    }
}


extension SessionReplayProxyReentrancyTests {

    // MARK: - Test support

    /// Runs `work` on another thread and fails if it does not return within the timeout.
    private func runOffMain(_ work: @escaping () -> Void) throws {
        let returned = DispatchSemaphore(value: 0)
        DispatchQueue.global()
            .async {
                work()
                returned.signal()
            }

        guard returned.wait(timeout: .now() + Self.timeout) == .success else {
            throw ProxyBlockedError()
        }
    }

    /// Calls `start()` on another thread while `handleTransition` runs on a stand-in for the main
    /// thread, and the module's start waits for that thread, as `DispatchQueue.main.sync` does.
    ///
    /// Fails if the handler or `start()` does not return within the timeout: the handler waited for
    /// the thread in `start()`, which waited for the handler's thread.
    private func runWhileStartWaitsForHandlerThread(
        of proxy: SplunkAgent.SessionReplay,
        module: RecordingControlSpy,
        handleTransition: @escaping () -> Void
    ) throws {
        let handlerQueue = DispatchQueue(label: "SessionReplayProxyReentrancyTests.handler")
        let startIsCalling = DispatchSemaphore(value: 0)
        module.onNextCall(.start) {
            startIsCalling.signal()
            handlerQueue.sync {}
        }

        let handled = DispatchSemaphore(value: 0)
        handlerQueue.async {
            guard startIsCalling.wait(timeout: .now() + Self.timeout) == .success else {
                return
            }

            handleTransition()
            handled.signal()
        }

        try runOffMain {
            _ = proxy.start()
        }

        XCTAssertEqual(handled.wait(timeout: .now()), .success, "The transition handler did not return.")
    }

    /// Checks that the module calls ran on the thread of `start()`, one at a time, and that the proxy
    /// still serves later calls.
    private func assertCallsMadeInOrder(by proxy: SplunkAgent.SessionReplay, module: RecordingControlSpy) throws {
        let thread = try XCTUnwrap(module.calls.first?.thread)
        XCTAssertTrue(module.calls.allSatisfy { $0.thread === thread }, "A module call ran on another thread.")
        XCTAssertEqual(module.overlaps, 0, "Two module calls ran at the same time.")
        try assertProxyStillServesCalls(proxy, module: module)
    }

    /// Checks that a later call from another thread still reaches the module.
    private func assertProxyStillServesCalls(_ proxy: SplunkAgent.SessionReplay, module: RecordingControlSpy) throws {
        let callsBefore = module.calls.count

        try runOffMain {
            _ = proxy.stop()
        }

        XCTAssertEqual(module.calls.count, callsBefore + 1, "A later stop() did not reach the module.")
        XCTAssertFalse(proxy.isDrainingModuleCalls, "A thread still makes module calls.")
        XCTAssertTrue(proxy.pendingModuleCalls.isEmpty, "Module calls are left in the queue.")
    }
}


/// A proxy call did not return within the timeout: a call waited for itself or for a thread that
/// waited for it.
private struct ProxyBlockedError: Error, CustomStringConvertible {
    var description: String {
        "The proxy call did not return within the timeout: a call waited for itself or for a thread that waited for it."
    }
}
