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

    // MARK: - Rotations

    func refreshSession() {
        let rotation = accessQueue.sync { () -> (closingSessionId: String, isBackgroundTimeout: Bool)? in
            if isInBackgroundTooLong() {
                return (currentSession.id, true)
            }

            if isSessionTooLong() {
                return (currentSession.id, false)
            }

            return nil
        }

        guard let rotation else {
            return
        }

        // Exceeding the limit for running in the background
        if rotation.isBackgroundTimeout {
            logger.log(level: .info) {
                "Current session length exceeded the length limit for running in background."
            }

            // No "previous session id" is linked, as the old "background" session
            // does not transition to the new session smoothly.
            rotateSession(previousSessionId: nil, isBackgroundTimeout: true)

            return
        }

        // Exceeding the limit for the length of one session
        logger.log(level: .info) {
            "Current session length exceeded the length limit."
        }

        // The old session transitions to the new session smoothly,
        // so it is linked as the previous session.
        rotateSession(previousSessionId: rotation.closingSessionId, isBackgroundTimeout: false)
    }

    /// Closes the current session and starts a new one.
    ///
    /// The new session holds its start event until it produces telemetry. A start event still held
    /// for the closed session is kept, as telemetry of that session can still be
    /// buffered, in flight or still running. It is dropped once newer sessions push it out of the held starts.
    ///
    /// - Parameter previousSessionId: A session id of the previous session, if the old session
    ///   "transitions smoothly" into the new session.
    func rotateSession(previousSessionId: String? = nil) {
        rotateSession(previousSessionId: previousSessionId, isBackgroundTimeout: false)
    }

    /// Closes the current session and starts a new one.
    ///
    /// - Parameters:
    ///   - previousSessionId: The new session's `session.previous_id`, if the old session
    ///     "transitions smoothly" into the new session.
    ///   - isBackgroundTimeout: Whether the session stayed in the background for too long. The
    ///     background mark is then cleared; otherwise a mark restarts at the rotation.
    private func rotateSession(previousSessionId: String?, isBackgroundTimeout: Bool) {
        // We will announce our intention to close the session
        NotificationCenter.default.post(
            name: Self.sessionWillResetNotification,
            object: currentSessionId
        )

        let screenName = screenNameForSessionStart()

        replaceCurrentSession(previousSessionId: previousSessionId, screenName: screenName)

        accessQueue.sync {
            // A background timeout ends the background stay. Any other rotation while in the background
            // refreshes the `enterBackground` timestamp, so the new session's timeout starts now.
            if enterBackground != nil {
                enterBackground = isBackgroundTimeout ? nil : Date()
            }
        }

        // We will announce that the session closing is done, with the new session's previous session
        NotificationCenter.default.post(
            name: Self.sessionDidResetNotification,
            object: currentSessionId,
            userInfo: previousSessionId.map { [Self.previousSessionIdUserInfoKey: $0] }
        )
    }


    // MARK: - Length checks

    /// Callers must hold the access queue.
    private func isSessionTooLong() -> Bool {
        let sessionLength = Date().timeIntervalSince(currentSession.start)
        return sessionLength > maxSessionLength
    }

    /// Callers must hold the access queue.
    private func isInBackgroundTooLong() -> Bool {
        guard
            let enterBackground
        else {
            return false
        }

        let timeInBackground = Date().timeIntervalSince(enterBackground)
        return timeInBackground > sessionTimeout
    }
}
