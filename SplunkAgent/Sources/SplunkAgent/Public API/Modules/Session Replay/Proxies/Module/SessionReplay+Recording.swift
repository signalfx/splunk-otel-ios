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

    /// Starts recording or holds the request until a session exists.
    ///
    /// An idle caller drains the module calls itself. During an active drain, any caller can
    /// queue its request and return, including a synchronous status observer on another thread.
    @discardableResult
    func start() -> any SessionReplayModule {
        recording.start()
        return self
    }

    @discardableResult
    func stop() -> any SessionReplayModule {
        recording.stop()
        return self
    }
}


/// Performs only recording operations.
///
/// The recording owner calls it from one drainer at a time.
protocol SessionReplayRecordingControl: AnyObject, Sendable {
    /// Returns whether the call was made, including the result of a conditional stop.
    func perform(_ call: SessionReplayRecording.ModuleCall) -> Bool
}


/// Adapts the pinned Replay module without transferring its preferences or public proxy.
///
/// Unchecked Sendable covers the weak link, assigned only at initialization. One owner invokes
/// these recording operations serially. Each invocation retains the module through the call.
final class SessionReplayModuleRecordingControl: SessionReplayRecordingControl, @unchecked Sendable {
    private weak var module: CiscoSessionReplay.SessionReplay?

    init(module: CiscoSessionReplay.SessionReplay) {
        self.module = module
    }

    func perform(_ call: SessionReplayRecording.ModuleCall) -> Bool {
        guard let module else {
            return false
        }

        switch call {
        case .start:
            module.start()

        case .stop:
            module.stop()

        case .stopIfRecording:
            guard module.state.isRecording else {
                return false
            }

            module.stop()
        }

        return true
    }
}
