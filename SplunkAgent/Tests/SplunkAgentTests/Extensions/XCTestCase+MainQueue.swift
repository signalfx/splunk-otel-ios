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
import XCTest

extension XCTestCase {

    // MARK: - Main queue

    /// Runs a block on a background thread and blocks the calling thread until it returns.
    ///
    /// Called from the main thread, it does not run the main queue meanwhile, so work the block
    /// schedules on the main queue is still waiting when this method returns. Use it only for short
    /// blocks that never wait for the main thread, or the test hangs.
    func runOffMainThread(_ block: @escaping () -> Void) {
        let finished = DispatchSemaphore(value: 0)

        DispatchQueue.global()
            .async {
                block()
                finished.signal()
            }

        finished.wait()
    }

    /// Waits until the main queue has run the blocks scheduled on it before this call.
    func drainMainQueue() {
        let drained = expectation(description: "Main queue drained")

        DispatchQueue.main.async {
            drained.fulfill()
        }

        wait(for: [drained], timeout: 5)
    }
}
