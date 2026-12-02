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

    func storeEndOfCurrentSessionLocked(at timestamp: Date) -> SessionItem? {
        guard var session = currentSession else {
            return nil
        }

        session.closed = true
        session.end = timestamp

        if let index = sessionsModel.sessions.firstIndex(where: { $0.id == session.id }) {
            sessionsModel.sessions[index] = session
        }

        sessionsModel.sync()

        return session
    }

    func closePersistedSession(at timestamp: Date) {
        guard let index = sessionsModel.sessions.lastIndex(where: { !($0.closed ?? false) }) else {
            return
        }

        sessionsModel.sessions[index].closed = true
        sessionsModel.sessions[index].end = timestamp
        sessionsModel.sync()
    }


    // MARK: - Stored sessions read failure

    /// Logs the error that made reading the stored sessions fail, once.
    ///
    /// The agent calls this right after activation, when its log processor exists.
    ///
    /// - Returns: The logged message, or `nil` when there is no error or it was logged already.
    @discardableResult
    func logStoredSessionsReadFailure() -> String? {
        guard let error = synchronized({ sessionsModel.takeReadFailure() }) else {
            return nil
        }

        let message = {
            "Could not decode stored sessions, so session history starts empty: \(error)"
        }

        logger.log(level: .error) {
            message()
        }

        return message()
    }
}
