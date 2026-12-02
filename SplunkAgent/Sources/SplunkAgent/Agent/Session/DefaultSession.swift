//
/*
Copyright 2025 Splunk Inc.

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
import Combine
import Foundation
internal import SplunkCommon

/// The object implements the management of the current session.
class DefaultSession: AgentSession {

    // MARK: - Private

    /// Serializes external access to stored data.
    private let accessQueue: DispatchQueue

    var refreshJob: RepeatingJob?

    let sessionsModel: SessionsModel
    private(set) lazy var currentSession: SessionItem = startSession()

    private var lastActivity: Date?

    var enterBackground: Date?

    /// Reads the application state again on the main thread if it was unknown at installation.
    ///
    /// Set once, by ``startTimeoutIfInstalledInBackground()``.
    var launchObservation: AnyCancellable?

    /// Whether the installation's state check still waits for a known state, accessed only on `accessQueue`.
    private var isLaunchCheckPending = false

    /// Start events held back until their sessions produce telemetry that is accepted for export, oldest first.
    ///
    /// Holds the current session and the sessions it replaced, as their late telemetry still carries their
    /// ids. Bounded by ``maxHeldSessionStarts``. Accessed only on `accessQueue`.
    var pendingSessionStarts: [PendingSessionStart] = []

    let logger = DefaultLogAgent(poolName: PackageIdentifier.instance(), category: "Agent")
    let resetNotifications: SessionResetNotifications

    /// The center for application lifecycle notifications and the session's reset notifications.
    let notificationCenter: NotificationCenter

    /// Reads the application state; see ``currentApplicationActivity()``.
    let applicationActivity: () -> ApplicationActivity

    /// The tokens of the lifecycle observers on `notificationCenter`, removed in `deinit`.
    var lifecycleObservers: [NSObjectProtocol] = []


    // MARK: - Test support

    var testSessionTimeout: Double?
    var testMaxSessionLength: Double?


    // MARK: - Public

    /// The agent instance to which the session belongs.
    unowned var owner: SplunkRum?

    /// Defines the minimum session refresh interval (defined in seconds).
    ///
    /// Default value is 1 second.
    var sessionRefreshInterval: Double = 1


    // MARK: - Computed properties

    var currentSessionId: String {
        accessQueue.sync {
            currentSession.id
        }
    }

    var currentSessionItem: SessionItem {
        accessQueue.sync {
            currentSession
        }
    }

    var currentSessionStart: Date {
        accessQueue.sync {
            currentSession.start
        }
    }

    var currentSessionLastActivity: Date {
        accessQueue.sync {
            lastActivity ?? currentSession.start
        }
    }

    func trackActivity(at date: Date) {
        accessQueue.async { [weak self] in
            guard let self else {
                return
            }

            let baseline = lastActivity ?? currentSession.start

            lastActivity = max(baseline, date)
        }
    }

    func trackAcceptedTelemetry(forSessionId sessionId: String) {
        accessQueue.async { [weak self] in
            // The pending state is cleared first, as sending the event produces telemetry itself.
            guard let self, let index = pendingSessionStarts.firstIndex(where: { $0.session.id == sessionId }) else {
                return
            }

            let pending = pendingSessionStarts.remove(at: index)

            sendSessionStart(
                sessionId: pending.session.id,
                timestamp: pending.session.start,
                previousSessionId: pending.previousSessionId,
                screenName: pending.screenName
            )
        }
    }

    /// Holds the start event of the initial session until the session produces telemetry, and its
    /// did-reset notification until ``releaseInitialSessionNotification()``.
    ///
    /// A session without telemetry then contains no events at all, instead of a lone
    /// zero-duration session start event. Sessions created by ``rotateSession(previousSessionId:)``
    /// hold their start event themselves.
    func scheduleSessionStart() {
        let screenName = screenNameForSessionStart()

        accessQueue.sync {
            holdSessionStart(PendingSessionStart(session: currentSession, previousSessionId: nil, screenName: screenName))
            resetNotifications.hold(.init(sessionId: currentSession.id, previousSessionId: nil))
        }
    }


    // MARK: - Installation state check

    /// Sets whether the installation's state check waits for a known state, and returns the previous value.
    @discardableResult
    func setLaunchCheckPending(_ isPending: Bool) -> Bool {
        accessQueue.sync {
            let wasPending = isLaunchCheckPending
            isLaunchCheckPending = isPending

            return wasPending
        }
    }


    // MARK: - Initialization

    /// Creates the session management with its first session.
    ///
    /// The session is not refreshed, and so not rotated, until ``startRefreshing()``.
    required init(
        sessionsModel: SessionsModel = SessionsModel(),
        notificationCenter: NotificationCenter = .default,
        applicationActivity: @escaping () -> ApplicationActivity = DefaultSession.currentApplicationActivity
    ) {
        self.sessionsModel = sessionsModel
        self.notificationCenter = notificationCenter
        resetNotifications = SessionResetNotifications(notificationCenter: notificationCenter)
        self.applicationActivity = applicationActivity

        let queueName = PackageIdentifier.default(named: "sessionAccess")
        accessQueue = DispatchQueue(label: queueName)

        // Initiates session resuming process
        _ = currentSessionId
    }

    deinit {
        refreshJob?.suspend()
        refreshJob = nil

        lifecycleObservers.forEach(notificationCenter.removeObserver)
    }


    // MARK: - Sessions identification

    func sessionId(for timestamp: Date) -> String? {
        accessQueue.sync {
            session(for: timestamp)?.id
        }
    }

    private func session(for timestamp: Date) -> SessionItem? {
        // The individual records should follow each other by time,
        // but we won't rely on that for this case.
        let sorted = sessionsModel.sessions
            .sorted { first, second in
                first.start > second.start
            }

        // Corresponding session candidate
        let session = sorted.first { item in
            item.start < timestamp
        }

        // Verify that the session falls within the limits
        // defined by the configurations
        if let session,
            session.start + maxSessionLength + sessionRefreshInterval + (refreshJob?.tolerance ?? 0.0) > timestamp
        {
            return session
        }

        return nil
    }


    // MARK: - Business logic

    /// Starts a new session by first purging old data, closing previous session and then starting a new session.
    func startSession() -> SessionItem {
        // Before restoring the session,
        // we need to delete the outdated data
        sessionsModel.purge()

        // Close previous session
        if var previousSession = sessionsModel.sessions.last,
            !(previousSession.closed ?? false)
        {
            previousSession.closed = true

            // Updates corresponding item in `SessionsModel`
            let previousSessionIndex = sessionsModel.sessions.firstIndex { item in
                item.id == previousSession.id
            }

            if let previousSessionIndex {
                sessionsModel.sessions[previousSessionIndex] = previousSession
            }

            let previousSessionId = previousSession.id

            logger.log(level: .info) {
                "Previous session (id \(previousSessionId)) has been closed."
            }
        }

        // Create a new session and save changes.
        let newSession = createSession()
        sessionsModel.sync()

        return newSession
    }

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
    /// The did-reset notifications of earlier changes are posted first. If an observer of them has
    /// already replaced the session, this rotation does not happen.
    ///
    /// - Parameter previousSessionId: A session id of the previous session, if the old session
    ///   "transitions smoothly" into the new session.
    func rotateSession(previousSessionId: String? = nil) {
        let closingSessionId = currentSessionId

        // Earlier changes are announced first. An observer of them can already have replaced the session
        resetNotifications.releaseHeld()
        guard currentSessionId == closingSessionId else {
            return
        }

        // We will announce our intention to close the session
        resetNotifications.postWillReset(closingSessionId: closingSessionId)

        // Performs the closing of the existing session and creates a fresh new one
        closeSession()
        currentSession = createSession()

        let screenName = screenNameForSessionStart()

        // Reset in-memory last-activity for the new session
        accessQueue.sync {
            lastActivity = nil

            // The replaced session's start stays held, as its late telemetry can still release it
            holdSessionStart(
                PendingSessionStart(session: currentSession, previousSessionId: previousSessionId, screenName: screenName)
            )
        }

        // Save changes into cache
        sessionsModel.sync()

        // If we are rotating a session while in the background,
        // refresh the `enterBackground` timestamp as well
        if enterBackground != nil {
            enterBackground = Date()
        }

        // We will announce that the session closing is done, with the held start's previous session
        resetNotifications.postDidReset(.init(sessionId: currentSessionId, previousSessionId: previousSessionId))
    }

    func createSession() -> SessionItem {
        let newSession = SessionItem(
            id: String.uniqueHexIdentifier(ofLength: 32),
            start: Date()
        )

        // Adds new session item into `SessionsModel`
        sessionsModel.sessions.append(newSession)

        logger.log(level: .info) {
            "New session with id \(newSession.id) has been created."
        }

        return newSession
    }

    func closeSession() {
        currentSession.closed = true

        let currentSessionId = currentSession.id

        // Updates corresponding item in `SessionsModel`
        let currentSessionIndex = sessionsModel.sessions.firstIndex { item in
            item.id == currentSessionId
        }

        if let currentSessionIndex {
            sessionsModel.sessions[currentSessionIndex] = currentSession
        }

        logger.log(level: .info) {
            "Current session (id \(currentSessionId)) has been closed."
        }
    }

    func endSession() {
        closeSession()
        // Nothing is posted at termination, so a held did-reset of the initial session is dropped
        resetNotifications.dropHeld()

        // Save changes into cache
        sessionsModel.sync()
    }
}
