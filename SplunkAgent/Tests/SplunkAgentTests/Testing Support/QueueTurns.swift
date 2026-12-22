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

/// Runs work off the main thread, as an installation by a cross-platform framework runs, and waits for
/// the main queue to run what is queued there.
enum QueueTurns {

    /// Runs `work` on a serial queue of its own, never on the main thread.
    ///
    /// The caller is suspended, not blocked, so the main queue keeps running blocks meanwhile.
    static func onOwnQueue<Value>(_ work: @escaping () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            DispatchQueue(label: "queueTurns.ownQueue")
                .async {
                    continuation.resume(returning: work())
                }
        }
    }

    /// Runs `work` on a serial queue of its own and blocks the calling thread until it returns.
    ///
    /// Called on the main thread, the main queue runs no block meanwhile, so a block that `work` queues
    /// there still waits when this method returns. `work` must not wait for the main thread.
    static func onOwnQueueBlockingCaller<Value>(_ work: @escaping () -> Value) -> Value {
        let done = DispatchSemaphore(value: 0)
        var result: Value?

        DispatchQueue(label: "queueTurns.ownQueue")
            .async {
                result = work()
                done.signal()
            }
        done.wait()

        guard let result else {
            preconditionFailure("The work on the own queue returned no value.")
        }

        return result
    }

    /// Runs `work` off main and fails the test if it does not finish before the timeout.
    ///
    /// The caller stays blocked while waiting. A caller on main can check that the worker finishes
    /// before the main queue runs any queued work.
    static func waitForWorker(timeout: DispatchTimeInterval = .seconds(5), _ work: @escaping @Sendable () -> Void) throws {
        let worker = DispatchWorkItem(block: work)
        DispatchQueue.global().async(execute: worker)
        guard worker.wait(timeout: .now() + timeout) == .success else {
            throw WorkerTimeout()
        }
    }

    /// Returns after the main queue has run every block enqueued before the call.
    @MainActor
    static func mainQueueTurn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
    }
}


private struct WorkerTimeout: Error, CustomStringConvertible {
    var description: String {
        "The test worker did not return before its timeout."
    }
}
