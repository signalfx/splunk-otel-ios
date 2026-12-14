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

extension SessionReplay {

    // MARK: - Module calls

    /// A call to the module that the proxy decides under `recordingLock` and makes outside it.
    enum ModuleCall: Equatable {

        /// Calls the module's `start()`.
        case start

        /// Calls the module's `stop()`.
        case stop

        /// Calls the module's `stop()` only if the module records.
        ///
        /// The module reads its own state when the call is made, after the calls queued before it.
        case stopIfRecording

        /// Ends the current data chunk and begins a new one, so a chunk belongs to exactly one session.
        ///
        /// `startNewDataChunk()` is the only cut point the recording module exposes. The recording
        /// module has no API to split a finished chunk.
        case cut
    }

    /// Decides module calls under the lock, then makes them outside it, one caller at a time.
    ///
    /// A status observer can call the proxy while the module is inside a synchronous status post.
    /// That observer may run on another thread. Callers therefore always enqueue and return if a
    /// drain is active. The drainer makes the calls in order and releases ownership under the
    /// lock after the last call, so a request can never be left without a drainer.
    ///
    /// Calls queued while an app thread drains can run on that thread, including transitions
    /// received on main. Apps that call the proxy only on main still make every module call there.
    func changeRecording(_ decide: () -> Void) {
        recordingLock.lock()
        defer { recordingLock.unlock() }

        decide()
        guard !isDrainingModuleCalls, !pendingModuleCalls.isEmpty else {
            return
        }

        isDrainingModuleCalls = true
        while !pendingModuleCalls.isEmpty {
            let call = pendingModuleCalls.removeFirst()

            recordingLock.unlock()
            let madeCall = make(call)
            recordingLock.lock()

            count(madeCall)
        }
        isDrainingModuleCalls = false
    }

    /// Makes one module call.
    ///
    /// Callers do not hold `recordingLock`.
    ///
    /// - Returns: The call made, or `nil` when the call was not needed.
    private func make(_ call: ModuleCall) -> ModuleCall? {
        switch call {
        case .start:
            recordingControl.startRecording()

        case .stop:
            recordingControl.stopRecording()

        case .stopIfRecording:
            guard recordingControl.isRecording else {
                return nil
            }

            recordingControl.stopRecording()

            return .stop

        case .cut:
            recordingControl.startNextDataChunk()
        }

        return call
    }

    /// Counts a module call for unit tests.
    ///
    /// Callers hold `recordingLock`.
    private func count(_ call: ModuleCall?) {
        guard let call else {
            return
        }

        switch call {
        case .start:
            startOperationsCount += 1

        case .stop:
            stopOperationsCount += 1

        case .cut:
            cutOperationsCount += 1

        case .stopIfRecording:
            break
        }
    }
}
