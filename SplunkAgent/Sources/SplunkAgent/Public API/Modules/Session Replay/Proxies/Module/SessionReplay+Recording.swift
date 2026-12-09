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

extension SessionReplay {

    // MARK: - Recording management

    @discardableResult
    func start() -> any SessionReplayModule {
        recordingControl.startRecording()

        return self
    }

    @discardableResult
    func stop() -> any SessionReplayModule {
        recordingControl.stopRecording()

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
