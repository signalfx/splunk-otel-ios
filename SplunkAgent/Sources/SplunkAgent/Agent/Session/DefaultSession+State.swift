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

internal import CiscoLogger
import Foundation

extension DefaultSession {

    // MARK: - Inline types

    /// Value stored by the session's private queue owner.
    struct State {

        // MARK: - State

        let logger: DefaultLogAgent
        let idGenerator: @Sendable () -> String
        let scheduleDeadline: @Sendable (Date, @escaping @Sendable () -> Void) -> SessionDeadlineCall?

        var lifecycleObservers: LifecycleObservers?
        var deadlineCall: SessionDeadlineCall?
        var lastDeadlineCallRun: Date?
        var currentSession: SessionItem?
        var crashSessionIdPublisher: (@Sendable (String?) -> Void)?
        var lastActivity: Date?
        var isActivated = false
        var observedActiveBeforeActivation = false
        var willResetSessionId: String?
        var pendingActivationAfterReset = false

        var enterBackground: Date? {
            didSet {
                backgroundEntryRevision &+= 1
                hasProvisionalBackgroundEntry = false
            }
        }

        private(set) var backgroundEntryRevision: UInt = 0
        var hasProvisionalBackgroundEntry = false
        var launchObservation: LaunchObservation?
        var isLaunchCheckPending = false
        var isRefreshing = false
        var pendingForegroundExpiry: ForegroundExpiry?
        var automaticRefreshStopped = false
        var isTerminating = false
        var pendingSessionStarts: [PendingSessionStart] = []
        var testSessionTimeout: Double?
        var testMaxSessionLength: Double?
        /// Weak owner for the session's named operations.
        ///
        /// Installation publishes the event manager before activation. The configuration
        /// handler guards its snapshot.
        weak var owner: SplunkRum?
        weak var currentScreenName: CurrentScreenName?


        // MARK: - Current session

        var currentSessionLastActivity: Date? {
            currentSession.map { lastActivity ?? $0.start }
        }

        var currentSessionSnapshot: SessionSnapshot? {
            currentSession.map { SessionSnapshot(session: $0, lastActivity: lastActivity ?? $0.start) }
        }
    }
}
