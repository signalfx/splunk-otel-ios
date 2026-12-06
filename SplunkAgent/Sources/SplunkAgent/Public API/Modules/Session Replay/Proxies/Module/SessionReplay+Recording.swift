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

internal import CiscoSessionReplay
import Foundation

extension SessionReplay {

    // MARK: - Recording management

    // `start()` and `stop()` call the module on the caller's thread. Session transitions call it
    // on the main thread. A caller on the main thread, a session transition or a `start()` or
    // `stop()` call, leaves its calls to a `start()` or `stop()` call that is calling the module on
    // another thread, so the main thread never waits for that thread. Each side decides under
    // `recordingLock` and then calls the module outside it, one caller at a time (see
    // `changeRecording(waitsForOtherThread:_:)`), so a call from another thread cannot interleave
    // with a session change: a `start()` that finds a session starts the module before the session
    // end stops it, and a `start()` that finds none is held until the next session creation. A call
    // made from inside a module call, by an observer of the module's status, queues its calls: they
    // run after that module call returns, in first in, first out order, so calls queued earlier run
    // first.

    @discardableResult
    func start() -> any SessionReplayModule {
        changeRecording(waitsForOtherThread: !Thread.isMainThread) {
            recordingRequested = true

            guard hasCurrentSession() else {
                // The handler of the next session creation starts the module.
                isStartHeld = true

                return
            }

            startModuleForCurrentSessionLocked()
        }

        return self
    }

    @discardableResult
    func stop() -> any SessionReplayModule {
        changeRecording(waitsForOtherThread: !Thread.isMainThread) {
            recordingRequested = false
            isStartHeld = false
            pendingModuleCalls.append(.stop)
        }

        return self
    }
}


/// The module calls that drive a recording.
///
/// The proxy makes these calls through this protocol, so a test can observe them.
protocol SessionReplayRecordingControl: AnyObject {

    /// Calls the module's `start()`.
    func startRecording()

    /// Calls the module's `stop()`.
    func stopRecording()

    /// Calls the module's `startNewDataChunk()`.
    func startNextDataChunk()

    /// Whether the module records now.
    var isRecording: Bool { get }
}

extension CiscoSessionReplay.SessionReplay: SessionReplayRecordingControl {
    func startRecording() {
        start()
    }

    func stopRecording() {
        stop()
    }

    func startNextDataChunk() {
        startNewDataChunk()
    }

    var isRecording: Bool {
        state.isRecording
    }
}
