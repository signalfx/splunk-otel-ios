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
        // Exceeding the limit for running in the background
        if isInBackgroundTooLong() {
            logger.log(level: .info) {
                "Current session length exceeded the length limit for running in background."
            }

            enterBackground = nil

            // No "previous session id" is linked, as the old "background" session
            // does not transition to the new session smoothly.
            rotateSession()

            return
        }

        // Exceeding the limit for the length of one session
        if isSessionTooLong() {
            logger.log(level: .info) {
                "Current session length exceeded the length limit."
            }

            // The old session transitions to the new session smoothly,
            // so it is linked as the previous session.
            rotateSession(previousSessionId: currentSessionId)

            return
        }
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
        // We will announce our intention to close the session
        NotificationCenter.default.post(
            name: Self.sessionWillResetNotification,
            object: currentSessionId
        )

        let screenName = screenNameForSessionStart()

        replaceCurrentSession(previousSessionId: previousSessionId, screenName: screenName)

        // If we are rotating a session while in the background,
        // refresh the `enterBackground` timestamp as well
        if enterBackground != nil {
            enterBackground = Date()
        }

        // We will announce that the session closing is done
        NotificationCenter.default.post(
            name: Self.sessionDidResetNotification,
            object: currentSessionId
        )
    }


    // MARK: - Length checks

    private func isSessionTooLong() -> Bool {
        let sessionLength = Date().timeIntervalSince(currentSession.start)
        return sessionLength > maxSessionLength
    }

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
