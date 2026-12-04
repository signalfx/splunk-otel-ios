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

import XCTest

extension XCTestCase {

    // MARK: - Simulated waiting

    /// Simulates the application running in time without interrupting it or putting the main thread to sleep.
    ///
    /// The method works as a non-blocking main thread. Thus, it can be used while waiting for a result
    /// or for an operation to complete.
    ///
    /// The method suspends the linear execution of the test but not the execution of the code under test,
    /// which differs from other options, such as the `sleep()` method.
    ///
    /// - Parameter duration: A waiting time in seconds.
    func simulateMainThreadWait(duration: TimeInterval) {
        // We need time to deliver and evaluate the expectation for the whole mechanism to work correctly.
        // This time window will guarantee that there will always be enough time for the expectation
        // to be satisfied and the `wait(for:timeout:)` method to always complete correctly.
        let deliveryTime: TimeInterval = 1

        // Simulate waiting on the main thread
        let waitExpectation = XCTestExpectation(description: "Waiting for \(duration) seconds.")
        let fireDuration: DispatchTime = .now() + duration

        DispatchQueue.main.asyncAfter(deadline: fireDuration) {
            waitExpectation.fulfill()
        }

        wait(for: [waitExpectation], timeout: duration + deliveryTime)
    }

    /// Waits on the main thread until a condition holds, checking it every 50 ms.
    ///
    /// The main run loop keeps running meanwhile, so a timer that does the work the condition waits
    /// for (as a session's refresh timer does) can run. The wait ends when the condition holds, so a main
    /// thread that stalls for a while only delays it; use a timeout that is long enough for a condition that
    /// never holds to be the only case that reaches it.
    ///
    /// - Parameters:
    ///   - timeout: The longest wait, in seconds.
    ///   - condition: Returns `true` once the wait can end; called on the main thread.
    ///
    /// - Returns: Whether the condition held before the timeout.
    func waitOnMainThread(timeout: TimeInterval = 60, until condition: @escaping () -> Bool) -> Bool {
        guard !condition() else {
            return true
        }

        let conditionHeld = XCTestExpectation(description: "Waiting for a condition.")
        let timer = Timer(timeInterval: 0.05, repeats: true) { timer in
            if condition() {
                timer.invalidate()
                conditionHeld.fulfill()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        defer { timer.invalidate() }

        return XCTWaiter().wait(for: [conditionHeld], timeout: timeout) == .completed
    }
}
