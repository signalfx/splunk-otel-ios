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
        struct Rotation {
            let closingSessionId: String
            let isBackgroundTimeout: Bool
            let revision: UInt?
        }

        let rotation = accessQueue.sync { () -> Rotation? in
            guard !isTerminating, !automaticRefreshStopped else {
                return nil
            }

            if hasPendingBackgroundTimeout {
                return Rotation(closingSessionId: currentSession.id, isBackgroundTimeout: true, revision: nil)
            }

            let limits = sessionLimits
            if isInBackgroundTooLong(timeout: limits.timeout) {
                return Rotation(closingSessionId: currentSession.id, isBackgroundTimeout: true, revision: backgroundEntryRevision)
            }

            if isSessionTooLong(limit: limits.maxLength) {
                return Rotation(closingSessionId: currentSession.id, isBackgroundTimeout: false, revision: backgroundEntryRevision)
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
            rotateSession(
                closingSessionId: rotation.closingSessionId,
                previousSessionId: nil,
                isBackgroundTimeout: true,
                backgroundRevision: rotation.revision
            )

            return
        }

        // Exceeding the limit for the length of one session
        logger.log(level: .info) {
            "Current session length exceeded the length limit."
        }

        // The old session transitions to the new session smoothly,
        // so it is linked as the previous session.
        rotateSession(
            closingSessionId: rotation.closingSessionId,
            previousSessionId: rotation.closingSessionId,
            isBackgroundTimeout: false,
            backgroundRevision: rotation.revision
        )
    }

    /// Closes the current session and starts a new one.
    ///
    /// The new session holds its start event until it produces telemetry. A start event still held
    /// for the closed session is kept, as telemetry of that session can still be
    /// buffered, in flight or still running. It is dropped once newer sessions push it out of the held starts.
    ///
    /// The did-reset notifications of earlier changes are posted first. If an observer of them has
    /// already replaced the session, this rotation does not happen.
    ///
    /// - Parameter previousSessionId: A session id of the previous session, if the old session
    ///   "transitions smoothly" into the new session.
    func rotateSession(previousSessionId: String? = nil) {
        let (sessionId, revision) = accessQueue.sync { (currentSession.id, backgroundEntryRevision) }
        rotateSession(
            closingSessionId: sessionId,
            previousSessionId: previousSessionId,
            isBackgroundTimeout: false,
            backgroundRevision: revision
        )
    }

    /// Rotates the session if it is still the closing session.
    ///
    /// Only the caller that claims the closing session through ``willResetSessionId`` posts its will-reset
    /// notification and rotates it; overlapping rotations of the same session, from the refresh job and
    /// the lifecycle handlers, do nothing. The did-reset notification is queued in the same critical
    /// section that creates the new session, with that session's ID, so it carries the IDs of this
    /// rotation and keeps its place before the notification of any later rotation. It is posted after
    /// the critical section, so observers never run on the access queue.
    ///
    /// - Parameters:
    ///   - closingSessionId: The ID of the session to close.
    ///   - previousSessionId: The new session's `session.previous_id`, if the old session
    ///     "transitions smoothly" into the new session.
    ///   - isBackgroundTimeout: Whether the session stayed in the background for too long. The
    ///     background mark is then cleared; otherwise a mark restarts at the rotation.
    ///   - backgroundRevision: The live interval consumed by the rotation, if any.
    private func rotateSession(
        closingSessionId: String,
        previousSessionId: String?,
        isBackgroundTimeout: Bool,
        backgroundRevision: UInt?
    ) {
        // Earlier changes are announced first. An observer of them can already have replaced the session
        resetNotifications.releaseHeld()

        let claimed = accessQueue.sync { () -> Bool in
            guard !isTerminating, !automaticRefreshStopped, currentSession.id == closingSessionId, willResetSessionId != closingSessionId else {
                return false
            }

            willResetSessionId = closingSessionId

            return true
        }

        guard claimed else {
            return
        }

        // We will announce our intention to close the session
        resetNotifications.postWillReset(closingSessionId: closingSessionId)

        let screenName = screenNameForSessionStart()

        let rotated = accessQueue.sync { () -> Bool in
            willResetSessionId = nil

            // Only the claimant replaces the session, so this holds unless a later change breaks that rule
            guard !isTerminating, !automaticRefreshStopped, currentSession.id == closingSessionId else {
                return false
            }

            let newSession = replaceCurrentSessionLocked(previousSessionId: previousSessionId, screenName: screenName)

            // A background timeout ends the background stay. Any other rotation while in the background
            // refreshes the `enterBackground` timestamp, so the new session's timeout starts now.
            hasPendingBackgroundTimeout = false
            if enterBackground != nil, backgroundRevision == backgroundEntryRevision {
                enterBackground = isBackgroundTimeout ? nil : newSession.start
            }

            scheduleDeadlineLocked()

            // The did-reset carries this rotation's new session and the held start's previous session
            resetNotifications.enqueue(.init(sessionId: newSession.id, previousSessionId: previousSessionId))

            return true
        }

        guard rotated else {
            return
        }

        // Save changes into cache, outside the access queue
        saveSessions()

        // We will announce that the session closing is done
        resetNotifications.postQueuedOnMainThread()
    }
}
