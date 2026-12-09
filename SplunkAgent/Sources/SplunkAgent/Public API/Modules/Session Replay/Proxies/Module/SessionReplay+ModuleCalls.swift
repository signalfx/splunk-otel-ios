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

    /// Decides module calls under `recordingLock`, then makes them outside it, one caller at a time.
    ///
    /// `decide` updates the recording state and queues module calls in `pendingModuleCalls`. The
    /// module posts its status changes synchronously, so an observer can call `start()` or `stop()`
    /// again from inside a module call. Such a call on the same thread only decides and queues its
    /// calls, and returns: the outer caller makes them after the module call in progress, in first in,
    /// first out order, so calls queued earlier run first.
    ///
    /// When another thread makes module calls, a caller that waits for its turn waits until no thread
    /// makes them, then decides and makes its calls itself. So `start()` and `stop()` off the main
    /// thread call the module on the caller's thread before they return, and the session check and the
    /// module calls that depend on it stay one step. A caller that does not wait decides and queues its
    /// calls, and returns: the other thread makes them after the calls queued before them. No caller on
    /// the main thread waits: neither the session's transition handlers, which run there, nor `start()`
    /// and `stop()` called there. The module call in progress can wait for the main thread, for example
    /// when the module posts a status change and an app's observer added with `queue: .main` handles
    /// it, or in an observer that calls `DispatchQueue.main.sync`.
    ///
    /// Either way the calls are decided under `recordingLock` and run from one queue, first in, first
    /// out, by one thread at a time, so they run in the order they were decided, never overlap, and
    /// none is lost: the thread that makes them checks the queue under the lock before it stops.
    ///
    /// Because main-thread callers do not wait, their calls can run on an app thread that calls
    /// `start()` or `stop()`: a held start, the stop at a session end, the cut at a session rotation, and the calls
    /// of `start()` and `stop()` made on the main thread. Session Replay 2.0.0 has no locking, and the
    /// main thread also changes its recording state, so such a call can race with the module's own
    /// work on the main thread. This only widens a race the app already has when it calls `start()` or
    /// `stop()` off the main thread. An app that calls them only on the main thread gets no module call
    /// off the main thread.
    ///
    /// - Parameters:
    ///   - waitsForOtherThread: Whether to wait while another thread makes module calls, instead of
    ///     leaving the calls to it.
    ///   - decide: Runs under `recordingLock`.
    func changeRecording(waitsForOtherThread: Bool = true, _ decide: () -> Void) {
        recordingLock.lock()
        defer {
            recordingLock.unlock()
        }

        if let moduleCallThread {
            let isCurrentThread = pthread_equal(moduleCallThread, pthread_self()) != 0

            if isCurrentThread || !waitsForOtherThread {
                decide()

                return
            }
        }

        while moduleCallThread != nil {
            recordingLock.wait()
        }

        decide()
        moduleCallThread = pthread_self()

        while !pendingModuleCalls.isEmpty {
            let call = pendingModuleCalls.removeFirst()

            recordingLock.unlock()
            let madeCall = make(call)
            recordingLock.lock()

            count(madeCall)
        }

        moduleCallThread = nil
        recordingLock.broadcast()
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
