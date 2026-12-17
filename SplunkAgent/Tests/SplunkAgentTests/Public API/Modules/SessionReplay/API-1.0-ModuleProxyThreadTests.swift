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

/// The threads on which the proxy calls the module.
///
/// While a session exists, the proxy calls the module on the caller's thread. A start requested
/// while there is no session is held, and the main thread starts the module once when it handles
/// the next session creation.
final class SessionReplayAPI10ModuleProxyThreadTests: XCTestCase {

    // MARK: - A session exists

    func testOffMainStartStopUseCallerBeforeReturning() throws {
        let module = RecordingControlSpy()
        defer { withExtendedLifetime(module) {} }
        let proxy = SessionReplayTestBuilder.buildDefault(recordingControl: module) { true }

        let callerThread = LockedValue<Thread?>(nil)
        let callsWhenStartReturned = LockedValue(-1)
        let callsWhenStopReturned = LockedValue(-1)
        let returned = DispatchSemaphore(value: 0)

        DispatchQueue.global()
            .async {
                callerThread.value = Thread.current
                _ = proxy.start()
                callsWhenStartReturned.value = module.calls.count
                _ = proxy.stop()
                callsWhenStopReturned.value = module.calls.count
                returned.signal()
            }

        // The main thread does not run queued work while it waits here.
        XCTAssertEqual(returned.wait(timeout: .now() + 5), .success, "start() or stop() waited for the main thread.")

        let thread = try XCTUnwrap(callerThread.value)
        XCTAssertEqual(module.kinds, [.start, .stop])
        XCTAssertEqual(callsWhenStartReturned.value, 1, "start() returned before it started the module.")
        XCTAssertEqual(callsWhenStopReturned.value, 2, "stop() returned before it stopped the module.")
        XCTAssertTrue(module.calls.allSatisfy { $0.thread === thread }, "The module was called on another thread.")
    }

    func testSessionEndDuringOffMainStartStopsModuleLater() {
        let module = RecordingControlSpy()
        defer { withExtendedLifetime(module) {} }
        let hasSession = LockedValue(true)
        let mainThreadIsEnding = DispatchSemaphore(value: 0)

        let proxy = SessionReplayTestBuilder.buildDefault(recordingControl: module) {
            guard !Thread.isMainThread else {
                return hasSession.value
            }

            // The app thread has read the session. Before it calls the module, the main thread
            // ends the session and posts `.ended`.
            let existed = hasSession.value
            DispatchQueue.main.async {
                hasSession.value = false
                mainThreadIsEnding.signal()
                Self.post(.ended("session-a"))
            }
            _ = mainThreadIsEnding.wait(timeout: .now() + 5)

            return existed
        }

        let started = expectation(description: "start() returned on the app thread")
        DispatchQueue.global()
            .async {
                _ = proxy.start()
                started.fulfill()
            }
        wait(for: [started], timeout: 5)
        drainMainQueue()

        // The stop runs on the main thread, or on the app thread if that thread was still calling the
        // module when the main thread handled the end.
        XCTAssertEqual(module.kinds, [.start, .stop], "The session end did not stop the module after start() started it.")
        XCTAssertFalse(module.calls[0].isMainThread)
        XCTAssertEqual(module.overlaps, 0, "Two module calls ran at the same time.")
        XCTAssertTrue(proxy.recording.snapshot.isStartHeld, "The next session creation does not restart the requested recording.")

        _ = proxy.stop()
    }

    func testCreationAfterSessionFoundDoesNotRestartModule() {
        let module = RecordingControlSpy()
        defer { withExtendedLifetime(module) {} }

        // The session exists, and its `.created` is not posted yet, as after an off-main installation.
        let proxy = SessionReplayTestBuilder.buildDefault(recordingControl: module) { true }
        runOffMain {
            _ = proxy.start()
        }

        Self.post(.created("session-a"))

        XCTAssertEqual(module.kinds, [.start], "The creation started the module a second time.")
        XCTAssertEqual(module.calls.map(\.isMainThread), [false])

        _ = proxy.stop()
    }

    func testCreationDuringSessionlessOffMainStartRunsOnceOnMain() {
        let module = RecordingControlSpy()
        defer { withExtendedLifetime(module) {} }
        let hasSession = LockedValue(false)
        let mainThreadHandledCreation = DispatchSemaphore(value: 0)

        let proxy = SessionReplayTestBuilder.buildDefault(recordingControl: module) {
            guard !Thread.isMainThread else {
                return hasSession.value
            }

            // The app thread has found no session. Before it holds the start, the main thread
            // creates the session and posts `.created`. The handler must wait for the lock that
            // `start()` holds, and then find the held start. The app thread gives the handler time
            // to finish: it does so only if `start()` does not hold the lock, and then the handler
            // finds no held start and the recording never starts.
            let existed = hasSession.value
            DispatchQueue.main.async {
                hasSession.value = true
                Self.post(.created("session-a"))
                mainThreadHandledCreation.signal()
            }
            _ = mainThreadHandledCreation.wait(timeout: .now() + 0.2)

            return existed
        }

        let started = expectation(description: "start() returned on the app thread")
        DispatchQueue.global()
            .async {
                _ = proxy.start()
                started.fulfill()
            }
        wait(for: [started], timeout: 5)
        drainMainQueue()

        XCTAssertEqual(module.kinds, [.start], "The creation did not start the recording that start() requested.")
        XCTAssertEqual(module.calls.map(\.isMainThread), [true])
        XCTAssertFalse(proxy.recording.snapshot.isStartHeld, "The start is still held after the creation.")

        _ = proxy.stop()
    }


    // MARK: - No session

    func testHeldOffMainStartRunsOnceOnMainAtCreation() {
        let module = RecordingControlSpy()
        defer { withExtendedLifetime(module) {} }
        let hasSession = LockedValue(false)
        let proxy = SessionReplayTestBuilder.buildDefault(recordingControl: module) { hasSession.value }

        runOffMain {
            _ = proxy.start()
        }
        drainMainQueue()

        XCTAssertTrue(module.calls.isEmpty, "start() with no session called the module.")
        XCTAssertTrue(proxy.recording.snapshot.isStartHeld)

        // The session posts its creation on the main thread.
        hasSession.value = true
        Self.post(.created("session-a"))

        XCTAssertEqual(module.kinds, [.start])
        XCTAssertEqual(module.calls.map(\.isMainThread), [true])
        XCTAssertFalse(proxy.recording.snapshot.isStartHeld)

        Self.post(.created("session-a"))
        XCTAssertEqual(module.kinds, [.start], "A repeated creation started the module again.")

        _ = proxy.stop()
    }

    func testStopCancelsAHeldStart() {
        let module = RecordingControlSpy()
        defer { withExtendedLifetime(module) {} }
        let hasSession = LockedValue(false)
        let proxy = SessionReplayTestBuilder.buildDefault(recordingControl: module) { hasSession.value }

        runOffMain {
            _ = proxy.start()
            _ = proxy.stop()
        }

        XCTAssertFalse(proxy.recording.snapshot.isStartHeld)
        XCTAssertFalse(proxy.recording.snapshot.recordingRequested)

        hasSession.value = true
        Self.post(.created("session-a"))

        XCTAssertEqual(module.kinds, [.stop], "The creation started the module after stop().")
    }

    func testTwoHeldStartsStartTheModuleOnce() {
        let module = RecordingControlSpy()
        defer { withExtendedLifetime(module) {} }
        let hasSession = LockedValue(false)
        let proxy = SessionReplayTestBuilder.buildDefault(recordingControl: module) { hasSession.value }

        let group = DispatchGroup()
        for _ in 0 ..< 2 {
            DispatchQueue.global()
                .async(group: group) {
                    _ = proxy.start()
                }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)

        hasSession.value = true
        Self.post(.created("session-a"))

        XCTAssertEqual(module.kinds, [.start])

        _ = proxy.stop()
    }


    // MARK: - First session after an off-main installation

    func testOffMainFirstSessionStartsModuleOnceOnMain() {
        // In foreground-aware mode, the session is created on the main queue, so the early start() is held.
        let session = Self.buildSession(allowBackgroundSessionCreation: false)
        let module = RecordingControlSpy()
        defer { withExtendedLifetime(module) {} }
        let proxy = SessionReplayTestBuilder.buildDefault(recordingControl: module, hasCurrentSession: session.replaySessionAvailability)

        runOffMainAsInstallation(of: session, startingWith: proxy)
        drainMainQueue()

        XCTAssertNotNil(session.currentSessionId)
        XCTAssertEqual(module.kinds, [.start])
        XCTAssertEqual(module.calls.map(\.isMainThread), [true])

        _ = proxy.stop()
    }

    func testCompatOffMainFirstSessionStartsOnceOnCaller() {
        // In compatibility mode, the session exists at once, and its `.created` comes later on the main queue.
        let session = Self.buildSession(allowBackgroundSessionCreation: true)
        let module = RecordingControlSpy()
        defer { withExtendedLifetime(module) {} }
        let proxy = SessionReplayTestBuilder.buildDefault(recordingControl: module, hasCurrentSession: session.replaySessionAvailability)

        runOffMainAsInstallation(of: session, startingWith: proxy)
        drainMainQueue()

        XCTAssertNotNil(session.currentSessionId)
        XCTAssertEqual(module.kinds, [.start], "The first session's creation started the module a second time.")
        XCTAssertEqual(module.calls.map(\.isMainThread), [false])

        _ = proxy.stop()
    }


    // MARK: - Concurrent calls

    func testConcurrentStartStopKeepModuleMatchingSession() {
        let module = RecordingControlSpy()
        defer { withExtendedLifetime(module) {} }
        let hasSession = LockedValue(false)
        let proxy = SessionReplayTestBuilder.buildDefault(recordingControl: module) { hasSession.value }

        let group = DispatchGroup()
        for worker in 0 ..< 4 {
            DispatchQueue.global()
                .async(group: group) {
                    for call in 0 ..< 250 {
                        // A fixed pattern per thread: two starts, then one stop.
                        if (call + worker) % 3 == 2 {
                            _ = proxy.stop()
                        }
                        else {
                            _ = proxy.start()
                        }
                    }
                }
        }

        // Meanwhile the main thread creates and ends sessions, as the agent does.
        for cycle in 0 ..< 100 {
            hasSession.value = true
            Self.post(.created("session-\(cycle)"))
            hasSession.value = false
            Self.post(.ended("session-\(cycle)"))
        }
        XCTAssertEqual(group.wait(timeout: .now() + 10), .success)

        hasSession.value = true
        Self.post(.created("final"))

        XCTAssertEqual(module.overlaps, 0, "Two module calls ran at the same time.")
        XCTAssertEqual(module.isRecording, proxy.recording.snapshot.recordingRequested, "The module does not follow the last request.")
        XCTAssertFalse(proxy.recording.snapshot.isStartHeld)

        // A start on the main thread comes from a held start. It never follows a start with no stop between.
        let calls = module.calls
        for (previous, call) in zip(calls, calls.dropFirst()) where call.kind == .start && call.isMainThread {
            XCTAssertEqual(previous.kind, .stop, "A session creation started the module while it was started.")
        }

        _ = proxy.stop()
    }


    // MARK: - On the main thread

    func testMainStartStopReachModuleBeforeReturning() {
        let module = RecordingControlSpy()
        defer { withExtendedLifetime(module) {} }
        let proxy = SessionReplayTestBuilder.buildDefault(recordingControl: module) { true }

        _ = proxy.start()

        XCTAssertTrue(proxy.recording.snapshot.recordingRequested)
        XCTAssertEqual(module.kinds, [.start], "A main-thread start() must start the module before it returns.")

        _ = proxy.stop()

        XCTAssertFalse(proxy.recording.snapshot.recordingRequested)
        XCTAssertEqual(module.kinds, [.start, .stop], "A main-thread stop() must stop the module before it returns.")
        XCTAssertEqual(module.calls.map(\.isMainThread), [true, true])
    }
}


extension SessionReplayAPI10ModuleProxyThreadTests {

    // MARK: - Test support

    private static func post(_ transition: SessionTransition) {
        NotificationCenter.default.post(name: DefaultSession.sessionTransitionNotification, object: transition)
    }

    private static func buildSession(allowBackgroundSessionCreation: Bool) -> DefaultSession {
        DefaultSession(
            sessionsModel: SessionsModel(storage: UserDefaultsStorageTestBuilder.buildCleanStorage(named: UUID().uuidString)),
            allowBackgroundSessionCreation: allowBackgroundSessionCreation,
            applicationActivity: { .active },
            scheduleDeadline: { _, _ in nil }
        )
    }

    /// Runs `work` on another thread while the main thread waits without running queued work.
    private func runOffMain(_ work: @escaping () -> Void) {
        let returned = DispatchSemaphore(value: 0)
        DispatchQueue.global()
            .async {
                work()
                returned.signal()
            }

        XCTAssertEqual(returned.wait(timeout: .now() + 5), .success, "The call waited for the main thread.")
    }

    /// Activates and releases the session as `SplunkRum.install` does off the main thread, then calls
    /// `start()` as an app does right after installation.
    private func runOffMainAsInstallation(of session: DefaultSession, startingWith proxy: SplunkAgent.SessionReplay) {
        runOffMain {
            session.activate(waitsForInstall: true)
            session.releaseInitialSessionNotification()
            session.startRefreshing()
            _ = proxy.start()
        }
    }
}
