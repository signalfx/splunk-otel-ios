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
internal import SplunkCommon

/// A change of the current session: created, rotated or ended.
enum SessionTransition: Equatable {
    case created(String)
    case rotated(previous: String?, current: String)
    case ended(String)
}

extension DefaultSession {

    // MARK: - Business logic

    func refreshSession() {
        enum RefreshAction {
            case noChange
            case end(expectedId: String, at: Date, isBackgroundTimeout: Bool)
            case rotate(expectedId: String, previousId: String?, isBackgroundTimeout: Bool)
        }

        let timestamp = clock()
        let action = synchronized { () -> RefreshAction in
            guard isActivated, isRefreshing, let currentSession else {
                return .noChange
            }

            if isTerminating {
                return .noChange
            }

            if isInBackgroundTooLongLocked(at: timestamp) {
                if allowBackgroundSessionCreation {
                    return .rotate(expectedId: currentSession.id, previousId: nil, isBackgroundTimeout: true)
                }

                let end = expiryEndLocked(of: currentSession, at: timestamp)

                return .end(expectedId: currentSession.id, at: end, isBackgroundTimeout: true)
            }

            if isSessionTooLongLocked(at: timestamp) {
                if enterBackground != nil, !allowBackgroundSessionCreation {
                    let end = expiryEndLocked(of: currentSession, at: timestamp)

                    return .end(expectedId: currentSession.id, at: end, isBackgroundTimeout: false)
                }

                return .rotate(expectedId: currentSession.id, previousId: currentSession.id, isBackgroundTimeout: false)
            }

            return .noChange
        }

        switch action {
        case .noChange:
            return

        case let .end(expectedId, end, isBackgroundTimeout):
            logLengthLimit(isBackgroundTimeout: isBackgroundTimeout)
            endSession(expectedId: expectedId, at: end, isExpiry: true)

        case let .rotate(expectedId, previousId, isBackgroundTimeout):
            logLengthLimit(isBackgroundTimeout: isBackgroundTimeout)
            rotateSession(
                expectedId: expectedId,
                previousSessionId: previousId,
                at: timestamp,
                isBackgroundTimeout: isBackgroundTimeout
            )
        }
    }

    /// Logs which length limit the current session exceeded.
    private func logLengthLimit(isBackgroundTimeout: Bool) {
        if isBackgroundTimeout {
            logger.log(level: .info) {
                "Current session length exceeded the length limit for running in background."
            }
        }
        else {
            logger.log(level: .info) {
                "Current session length exceeded the length limit."
            }
        }
    }

    /// Rotates the current session.
    ///
    /// Does not link the previous ID unless passed.
    func rotateSession(previousSessionId: String? = nil) {
        guard let currentSessionId else {
            return
        }

        rotateSession(
            expectedId: currentSessionId,
            previousSessionId: previousSessionId,
            at: clock()
        )
    }

    func endSession() {
        guard let currentSessionId else {
            return
        }

        endSession(expectedId: currentSessionId, at: clock(), isExpiry: false)
    }

    /// Rotates the current session if it is still the expected one.
    ///
    /// `previousSessionId` becomes the new session's `session.previous_id`, which its `session.start` event
    /// carries when it is sent; the start is held first, then did-reset is posted.
    /// `isBackgroundTimeout` marks the compatibility-mode rotation after the background timeout.
    ///
    /// The held notifications of the first session are posted first. If an observer of them has already
    /// replaced the session, this rotation does not happen; nor does it after the termination, which can
    /// come while the will-reset notification is posted on another thread.
    func rotateSession(
        expectedId: String,
        previousSessionId: String?,
        at timestamp: Date,
        isBackgroundTimeout: Bool = false
    ) {
        // Earlier changes are announced first. An observer of them can already have replaced the session
        releaseInitialSessionNotification()

        // Only the caller that claims the reset posts the will-reset notification, so concurrent
        // or stale rotations and expiries of the same session do not post it again.
        let claimed = synchronized { () -> Bool in
            guard !isTerminating, currentSession?.id == expectedId, willResetSessionId != expectedId else {
                return false
            }

            willResetSessionId = expectedId

            return true
        }

        guard claimed else {
            return
        }

        resetNotifications.postWillReset(closingSessionId: expectedId)

        let screenName = screenNameForSessionStart()
        let newSession = synchronized { () -> SessionItem? in
            if willResetSessionId == expectedId {
                willResetSessionId = nil
            }

            // The termination keeps the session current, so the ID check alone cannot see a
            // termination during the will-reset notification. Nothing opens a session after it.
            guard !isTerminating, currentSession?.id == expectedId else {
                return nil
            }

            // The replaced session's start stays held, as its late telemetry can still release it
            closeCurrentSessionLocked(at: timestamp)
            let newSession = createSessionLocked(at: timestamp, previousSessionId: previousSessionId, screenName: screenName)

            // A rotation at the maximum length while backgrounded starts a fresh background interval
            // owned by the new session, so its timeout is measured from the rotation rather than
            // inherited. A rotation after the background timeout ends the interval, as the agent did
            // before `allowBackgroundSessionCreation` existed: the new session lasts until its
            // maximum length, unless a later background entry starts a new interval.
            if enterBackground != nil {
                enterBackground = isBackgroundTimeout ? nil : timestamp
                scheduleDeadlineLocked()
            }

            // The did-reset is queued with the change, so it keeps its place before any later change's
            enqueueTransitionLocked(.rotated(previous: previousSessionId, current: newSession.id))

            return newSession
        }

        guard newSession != nil else {
            return
        }

        saveSessions()
        resetNotifications.postQueuedOnMainThread()
    }

    /// Ends the current session if it is still the expected one.
    ///
    /// An expiry posts the will-reset notification before the close, as a rotation does, so its
    /// observers still see the closing session as current. If a rotation or another expiry of the
    /// same session has already claimed the will-reset notification, this expiry does not post it
    /// again. The did-reset notification follows the close, with no new session.
    func endSession(expectedId: String, at timestamp: Date, isExpiry: Bool) {
        // Earlier changes are announced first. An observer of them can already have replaced the session
        releaseInitialSessionNotification()

        var didClaimWillReset = false

        if isExpiry {
            let claim = synchronized { () -> (isCurrent: Bool, isClaimed: Bool) in
                guard !isTerminating, currentSession?.id == expectedId else {
                    return (false, false)
                }

                guard willResetSessionId != expectedId else {
                    return (true, false)
                }

                willResetSessionId = expectedId

                return (true, true)
            }

            guard claim.isCurrent else {
                return
            }

            didClaimWillReset = claim.isClaimed

            if didClaimWillReset {
                resetNotifications.postWillReset(closingSessionId: expectedId)
            }
        }

        let ended = synchronized { () -> Bool in
            // A newer session's reset may have claimed the slot while this expiry was posting.
            if didClaimWillReset, willResetSessionId == expectedId {
                willResetSessionId = nil
            }

            // The termination has stored the end and keeps the session current
            guard !isTerminating, currentSession?.id == expectedId else {
                return false
            }

            closeCurrentSessionLocked(at: timestamp)
            enqueueTransitionLocked(.ended(expectedId))

            return true
        }

        guard ended else {
            return
        }

        saveSessions()
        resetNotifications.postQueuedOnMainThread()
    }

    /// The moment an expired session stopped being eligible, not the later moment it was noticed.
    ///
    /// Callers must hold the access queue.
    private func expiryEndLocked(of session: SessionItem, at timestamp: Date) -> Date {
        let timeoutEnd = enterBackground.map { $0 + sessionTimeout } ?? timestamp
        let maximumEnd = session.start + maxSessionLength

        return min(timestamp, timeoutEnd, maximumEnd)
    }


    // MARK: - Did-reset queue

    /// Queues the notifications of the transition: the internal transition notification, then the public did-reset one.
    ///
    /// Callers hold the access queue and make the change in the same critical section, so the queue order is
    /// the order of the changes. They call ``SessionResetNotifications/postQueuedOnMainThread()`` after they
    /// leave the access queue, so observers never run inside it.
    func enqueueTransitionLocked(_ transition: SessionTransition) {
        resetNotifications.enqueue(
            .init(sessionId: transition.currentSessionId, previousSessionId: transition.previousSessionId, transition: transition)
        )
    }
}


extension SessionTransition {

    // MARK: - Session IDs

    /// The ID of the session that is current after the change, or `nil` if the change ended it.
    var currentSessionId: String? {
        switch self {
        case let .created(id):
            return id

        case .ended:
            return nil

        case let .rotated(_, current):
            return current
        }
    }

    /// The ID that did-reset reports as previous: the ended session, or for a rotation the new
    /// `session.start` event's `session.previous_id`.
    var previousSessionId: String? {
        switch self {
        case .created:
            return nil

        case let .ended(id):
            return id

        case let .rotated(previous, _):
            return previous
        }
    }
}


extension DefaultSession {

    // MARK: - Session transition notifications

    static let sessionTransitionNotification = Notification.Name(
        PackageIdentifier.default(named: "session-transition")
    )
}
