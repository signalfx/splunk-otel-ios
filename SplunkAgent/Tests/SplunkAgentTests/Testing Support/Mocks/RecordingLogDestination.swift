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

import CiscoLogger
import Foundation

/// Keeps the messages that the agent's loggers write to a log pool, so a test can read them.
///
/// Logging is asynchronous, so a test waits for a message with ``waitForMessage(containing:timeout:)``.
final class RecordingLogDestination: LogDestination, @unchecked Sendable {

    // MARK: - Private

    private let lock = NSLock()
    private var messages: [String] = []


    // MARK: - LogDestination

    func write(logMessage: LogMessage) {
        lock.withLock {
            messages.append(logMessage.message)
        }
    }


    // MARK: - Reading

    /// Waits until a written message contains `text`.
    ///
    /// The wait suspends instead of blocking its thread, as the logger delivers messages from tasks
    /// that need the threads of the same pool.
    ///
    /// - Returns: `true` if such a message was written within `timeout` seconds.
    func waitForMessage(containing text: String, timeout: TimeInterval = 5) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)

        while !contains(text) {
            guard Date() < deadline else {
                return false
            }

            try? await Task.sleep(nanoseconds: 20_000_000)
        }

        return true
    }


    /// Waits until messages that `logger` writes at the info level reach this destination.
    ///
    /// A new logger and a new log processor learn the pool's settings, and each other, asynchronously.
    /// Until they have, a message is dropped. Call this on a pool that only the test uses, before the
    /// action under test, so that the action's message is not lost to that start-up.
    ///
    /// - Returns: `true` if a message arrived within `timeout` seconds.
    func waitUntilReceiving(from logger: DefaultLogAgent, timeout: TimeInterval = 5) async -> Bool {
        let probe = "RecordingLogDestination probe \(UUID().uuidString)"
        let deadline = Date().addingTimeInterval(timeout)

        while Date() < deadline {
            logger.log(level: .info) { probe }

            if await waitForMessage(containing: probe, timeout: 0.1) {
                return true
            }
        }

        return false
    }


    // MARK: - Private methods

    private func contains(_ text: String) -> Bool {
        lock.withLock {
            messages.contains { $0.contains(text) }
        }
    }
}
