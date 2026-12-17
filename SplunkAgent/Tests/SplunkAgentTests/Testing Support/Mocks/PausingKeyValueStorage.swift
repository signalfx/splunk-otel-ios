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

/// An in-memory key-value storage that can pause its next update until the test resumes it.
///
/// A session saves its sessions with ``update(_:forKey:)`` while it rotates, so a test can hold a
/// rotation at that point and start another one meanwhile.
final class PausingKeyValueStorage: KeyValueStorage {

    // MARK: - Private

    private let lock = NSLock()
    private var values: [String: Any] = [:]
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


    // MARK: - KeyValueStorage

    func insert(_ value: Codable, forKey key: String) throws {
        lock.withLock {
            values[key] = value
        }
    }

    func read<T: Codable>(forKey key: String) throws -> T? {
        lock.withLock {
            values[key] as? T
        }
    }

    func update(_ value: Codable, forKey key: String) throws {
        let pauses = lock.withLock {
            defer { pausesNextUpdate = false }

            return pausesNextUpdate
        }

        if pauses {
            updatePaused.signal()
            updateResumed.wait()
        }

        lock.withLock {
            values[key] = value
        }
    }

    func delete(forKey key: String) throws {
        lock.withLock {
            values[key] = nil
        }
    }
}
