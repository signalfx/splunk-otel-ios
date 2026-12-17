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

    // MARK: - Foreground-aware session creation

    /// Creates the session in foreground-aware mode if the agent is activated and none exists.
    ///
    /// The caller supplies activity evidence from a UIKit read or a lifecycle event. Earlier
    /// activation recorded by the session also permits creation.
    /// When finishing an expiry, only an activation recorded while it owned the reset can create a session.
    func createSessionForActivationIfNeeded(isActive: Bool = true, finishingExpiryOf expiredId: String? = nil) {
        let timestamp = clock()
        let screenName = screenNameForSessionStart()

        let created = synchronized { () -> SessionItem? in
            if let expiredId, !finishExpiryDeliveryLocked(of: expiredId) {
                return nil
            }

            // Foreground handling can deliver a reset whose observers report a newer background entry.
            guard isActivated, !isTerminating, !automaticRefreshStopped, !allowBackgroundSessionCreation, enterBackground == nil else {
                return nil
            }

            if willResetSessionId != nil {
                pendingActivationAfterReset = pendingActivationAfterReset || isActive

                return nil
            }

            guard currentSession == nil else {
                return nil
            }

            // Until refreshes start, an active app is only recorded; `startRefreshing()` creates the session
            guard isRefreshing else {
                observedActiveBeforeActivation = observedActiveBeforeActivation || isActive
                return nil
            }

            guard isActive || observedActiveBeforeActivation else {
                return nil
            }

            observedActiveBeforeActivation = false

            let created = createSessionLocked(at: timestamp, previousSessionId: nil, screenName: screenName)
            enqueueTransitionLocked(.created(created.id))

            return created
        }

        guard created != nil else {
            return
        }

        saveSessions()
        resetNotifications.postQueuedOnMainThread()
    }


    /// Releases the delivered expiry and takes the activation recorded while it owned the reset.
    ///
    /// Callers must hold the access queue.
    private func finishExpiryDeliveryLocked(of expiredId: String) -> Bool {
        guard willResetSessionId == expiredId else {
            return false
        }

        willResetSessionId = nil
        defer { pendingActivationAfterReset = false }

        return pendingActivationAfterReset
    }
}
