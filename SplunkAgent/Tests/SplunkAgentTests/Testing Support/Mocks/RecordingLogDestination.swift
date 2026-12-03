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

    private let condition = NSCondition()
    private var messages: [String] = []


    // MARK: - LogDestination

    func write(logMessage: LogMessage) {
        condition.lock()
        messages.append(logMessage.message)
        condition.broadcast()
        condition.unlock()
    }


    // MARK: - Reading

    /// Waits until a written message contains `text`.
    ///
    /// - Returns: `true` if such a message was written within `timeout` seconds.
    func waitForMessage(containing text: String, timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)

        condition.lock()
        defer { condition.unlock() }

        while !messages.contains(where: { $0.contains(text) }) {
            guard condition.wait(until: deadline) else {
                return false
            }
        }

        return true
    }
}
