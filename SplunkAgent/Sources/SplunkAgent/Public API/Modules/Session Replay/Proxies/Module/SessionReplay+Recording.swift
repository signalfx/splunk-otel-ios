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
    // on the main thread. Each side holds `recordingLock` for its session check and the module
    // call, so a call from another thread cannot interleave with a session change: a `start()`
    // that finds a session starts the module before the session end stops it, and a `start()`
    // that finds none is held until the next session creation.

    @discardableResult
    func start() -> any SessionReplayModule {
        recordingLock.withLock {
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
        recordingLock.withLock {
            recordingRequested = false
            isStartHeld = false
            stopModuleLocked()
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
}
