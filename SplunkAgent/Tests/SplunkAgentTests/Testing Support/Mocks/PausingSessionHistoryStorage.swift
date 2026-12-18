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

@testable import SplunkAgent

/// A history writer that can pause its next update until the test resumes it.
///
/// A session saves its sessions with ``updateSessions(_:forKey:)`` while it rotates, so a test can hold a
/// rotation at that point and start another one meanwhile.
/// The lock guards the pause flag. Semaphores coordinate the pause.
/// A Mutex-backed state could provide checked conformance at a higher deployment floor.
final class PausingSessionHistoryStorage: SessionHistoryWriter, @unchecked Sendable {

    // MARK: - Private

    private let lock = NSLock()
    private var pausesNextUpdate = false
    private let updatePaused = DispatchSemaphore(value: 0)
    private let updateResumed = DispatchSemaphore(value: 0)


    // MARK: - Pausing

    /// Makes the next update wait for ``resumeUpdate()``.
    func pauseNextUpdate() {
        lock.withLock {
            pausesNextUpdate = true
        }
    }

    /// Waits until an update is paused.
    ///
    /// - Returns: `false` if no update was paused within the timeout.
    func waitUntilUpdatePaused(timeout: TimeInterval = 5) -> Bool {
        updatePaused.wait(timeout: .now() + timeout) == .success
    }

    /// Lets the paused update finish.
    func resumeUpdate() {
        updateResumed.signal()
    }


    // MARK: - SessionHistoryWriter

    func updateSessions(_: [SessionItem], forKey _: String) {
        let pauses = lock.withLock {
            defer { pausesNextUpdate = false }

            return pausesNextUpdate
        }

        if pauses {
            updatePaused.signal()
            updateResumed.wait()
        }
    }
}
