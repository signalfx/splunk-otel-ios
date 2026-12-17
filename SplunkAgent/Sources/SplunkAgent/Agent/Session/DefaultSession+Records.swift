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

extension DefaultSession {

    // MARK: - Session records

    var currentSessionId: String? {
        currentSession?.id
    }

    var currentSessionItem: SessionItem? {
        currentSession
    }

    var currentSessionStart: Date? {
        currentSession?.start
    }

    func closeCurrentSessionLocked(at timestamp: Date) {
        guard let session = finishCurrentSessionLocked(at: timestamp, keepingCurrent: false) else {
            return
        }

        logger.log(level: .info) {
            "Current session (id \(session.id)) has been closed."
        }
    }

    /// Termination telemetry from later observers still carries the current session ID.
    func closeCurrentSessionForTerminationLocked(at timestamp: Date) {
        guard let session = finishCurrentSessionLocked(at: timestamp, keepingCurrent: true) else {
            return
        }

        logger.log(level: .info) {
            "Current session (id \(session.id)) has been closed at termination."
        }
    }


    // MARK: - Stored sessions read failure

    /// Logs the error that made reading the stored sessions fail, once.
    ///
    /// The agent calls this right after activation, when its log processor exists.
    ///
    /// - Returns: The logged message, or `nil` when there is no error or it was logged already.
    @discardableResult
    func logStoredSessionsReadFailure() -> String? {
        guard let error = takeSessionHistoryReadFailure() else {
            return nil
        }

        let message = "Could not decode stored sessions, so session history starts empty: \(error)"

        logger.log(level: .error) {
            message
        }

        return message
    }
}
