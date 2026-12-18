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

struct ForegroundExpiry {
    let end: Date
    let wasBackgroundTimeout: Bool
}


extension DefaultSession {

    // MARK: - Business logic

    private enum RefreshAction {
        case noChange
        case end(expectedId: String, at: Date, isBackgroundTimeout: Bool)
        case rotate(expectedId: String, previousId: String?, isBackgroundTimeout: Bool, revision: UInt?)
    }

    func refreshSession() {
        let action = synchronized { refreshActionLocked(at: clock()) }

        switch action {
        case .noChange:
            return

        case let .end(expectedId, end, isBackgroundTimeout):
            logLengthLimit(isBackgroundTimeout: isBackgroundTimeout)
            endSession(expectedId: expectedId, at: end, isExpiry: true)

        case let .rotate(expectedId, previousId, isBackgroundTimeout, revision):
            logLengthLimit(isBackgroundTimeout: isBackgroundTimeout)
            rotateSession(
                expectedId: expectedId,
                previousSessionId: previousId,
                isBackgroundTimeout: isBackgroundTimeout,
                backgroundRevision: revision
            )
        }
    }

    private func refreshActionLocked(at timestamp: Date) -> RefreshAction {
        guard isActivated, isRefreshing, !isTerminating, !automaticRefreshStopped, let currentSession else {
            return .noChange
        }

        let recorded = pendingForegroundExpiry
        let limits = sessionLimits
        let backgroundExpired = recorded?.wasBackgroundTimeout ?? isInBackgroundTooLongLocked(at: timestamp, timeout: limits.timeout)
        guard recorded != nil || backgroundExpired || isSessionTooLongLocked(at: timestamp, limit: limits.maxLength) else {
            return .noChange
        }

        if !allowBackgroundSessionCreation, recorded != nil || enterBackground != nil {
            let end = recorded?.end ?? expiryEndLocked(of: currentSession, at: timestamp, limits: limits)
            return .end(expectedId: currentSession.id, at: end, isBackgroundTimeout: backgroundExpired)
        }

        return .rotate(
            expectedId: currentSession.id,
            previousId: backgroundExpired ? nil : currentSession.id,
            isBackgroundTimeout: backgroundExpired,
            revision: recorded == nil ? backgroundEntryRevision : nil
        )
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
        let (sessionId, revision) = synchronized { (currentSession?.id, backgroundEntryRevision) }
        guard let sessionId else {
            return
        }

        rotateSession(expectedId: sessionId, previousSessionId: previousSessionId, backgroundRevision: revision)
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
        isBackgroundTimeout: Bool = false,
        backgroundRevision: UInt?
    ) {
        // Earlier changes are announced first. An observer of them can already have replaced the session
        releaseInitialSessionNotification()

        guard claimReset(of: expectedId) else {
            return
        }

        resetNotifications.postWillReset(closingSessionId: expectedId)

        let screenName = screenNameForSessionStart()
        let newSession = synchronized { () -> SessionItem? in
            guard willResetSessionId == expectedId else {
                return nil
            }

            defer {
                willResetSessionId = nil
                pendingActivationAfterReset = false
            }

            // The termination keeps the session current, so the ID check alone cannot see a
            // termination during the will-reset notification. Nothing opens a session after it.
            guard !isTerminating, !automaticRefreshStopped, currentSession?.id == expectedId else {
                return nil
            }

            let timestamp = clock()
            pendingForegroundExpiry = nil
            // The replaced session's start stays held, as its late telemetry can still release it
            closeCurrentSessionLocked(at: timestamp)
            let newSession = createSessionLocked(at: timestamp, previousSessionId: previousSessionId, screenName: screenName)

            // A rotation at the maximum length while backgrounded starts a fresh background interval
            // owned by the new session, so its timeout is measured from the rotation rather than
            // inherited. A rotation after the background timeout ends the interval, as the agent did
            // before `allowBackgroundSessionCreation` existed: the new session lasts until its
            // maximum length, unless a later background entry starts a new interval.
            if enterBackground != nil, backgroundRevision == backgroundEntryRevision {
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
    /// same session has already claimed the transition, this call leaves the session to that owner.
    /// The did-reset notification follows the close, with no new session.
    func endSession(expectedId: String, at timestamp: Date, isExpiry: Bool) {
        // Earlier changes are announced first. An observer of them can already have replaced the session
        releaseInitialSessionNotification()

        if isExpiry {
            guard claimReset(of: expectedId) else {
                return
            }

            resetNotifications.postWillReset(closingSessionId: expectedId)
        }

        let ended = synchronized { () -> Bool in
            guard willResetSessionId == (isExpiry ? expectedId : nil) else {
                return false
            }

            // The termination has stored the end and keeps the session current
            guard !isTerminating, !automaticRefreshStopped, currentSession?.id == expectedId else {
                if isExpiry {
                    willResetSessionId = nil
                    pendingActivationAfterReset = false
                }

                return false
            }

            pendingForegroundExpiry = nil
            closeCurrentSessionLocked(at: timestamp)
            if isExpiry {
                enqueueTransitionLocked(.ended(expectedId)) { [weak self] in
                    self?.createSessionForActivationIfNeeded(finishingExpiryOf: expectedId)
                }
            }
            else {
                enqueueTransitionLocked(.ended(expectedId))
            }

            return true
        }

        guard ended else {
            return
        }

        saveSessions()
        resetNotifications.postQueuedOnMainThread()
    }

    /// Reserves the reset so observers can read the closing session throughout will-reset delivery.
    private func claimReset(of expectedId: String) -> Bool {
        synchronized {
            guard !isTerminating, !automaticRefreshStopped, currentSession?.id == expectedId, willResetSessionId == nil else {
                return false
            }

            willResetSessionId = expectedId

            return true
        }
    }

    /// The moment an expired session stopped being eligible, not the later moment it was noticed.
    ///
    /// Callers must hold the access queue.
    func expiryEndLocked(of session: SessionItem, at timestamp: Date, limits: (timeout: TimeInterval, maxLength: TimeInterval)) -> Date {
        let timeoutEnd = enterBackground.map { $0 + limits.timeout } ?? timestamp
        let maximumEnd = session.start + limits.maxLength

        return min(timestamp, timeoutEnd, maximumEnd)
    }


    // MARK: - Did-reset queue

    /// Binds the native crash cache and seeds it with the ID from this transaction.
    func setCrashSessionIdPublisher(_ publish: @escaping @Sendable (String?) -> Void) {
        synchronized {
            crashSessionIdPublisher = publish
            publishCrashSessionIdLocked(currentSession?.id)
        }
    }

    func publishCrashSessionIdLocked(_ id: String?) {
        crashSessionIdPublisher?(id)
    }

    /// Queues the notifications of the transition: the internal transition notification, then the public did-reset one.
    ///
    /// Callers hold the access queue and make the change in the same critical section, so the queue order is
    /// the order of the changes. They call ``SessionResetNotifications/postQueuedOnMainThread()`` after they
    /// leave the access queue, so observers never run inside it.
    func enqueueTransitionLocked(_ transition: SessionTransition, afterDelivery: SessionResetNotifications.AfterDelivery? = nil) {
        // UserDefaults can invoke app observers inline when the caller saves this change.
        publishCrashSessionIdLocked(transition.currentSessionId)
        resetNotifications.enqueue(
            .init(
                sessionId: transition.currentSessionId,
                previousSessionId: transition.previousSessionId,
                transition: transition,
                afterDelivery: afterDelivery
            )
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
