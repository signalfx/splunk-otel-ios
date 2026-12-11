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
    let accessQueue: DispatchQueue

    let scheduleDeadline: (Date, @escaping () -> Void) -> SessionDeadlineCall?

    /// Deadline state, guarded by the session access queue.
    var deadlineCall: SessionDeadlineCall?
    var lastDeadlineCallRun: Date?
    var isTerminating = false

    let sessionsModel: SessionsModel
    private(set) lazy var currentSession: SessionItem = startSession()

    private var lastActivity: Date?

    /// When the application last entered the background, until the foreground entry that follows.
    ///
    /// Guarded by the access queue.
    var enterBackground: Date? {
        didSet {
            backgroundEntryRevision &+= 1
            hasProvisionalBackgroundEntry = false
        }
    }

    /// A rotation can release the access queue while lifecycle callbacks record a newer interval.
    private(set) var backgroundEntryRevision: UInt = 0
    var hasProvisionalBackgroundEntry = false

    /// The session whose rotation has claimed the will-reset notification and not yet finished.
    ///
    /// Guarded by the access queue. Other callers that rotate the same session see it and do nothing,
    /// so the will-reset notification is posted once for each closing session.
    var willResetSessionId: String?

    /// Whether the session is refreshed and can rotate; see ``startRefreshing()``.
    ///
    /// Guarded by the access queue.
    var isRefreshing = false

    /// Whether a completed background interval expired the current session.
    ///
    /// A later entry can start its own interval before this expiry is processed.
    var hasPendingBackgroundTimeout = false

    /// The longest completed background stay before the session can read the installed agent's limit.
    ///
    /// Guarded by the access queue.
    var backgroundDurationBeforeRefreshing: TimeInterval?

    /// Prevents automatic refreshes on a retained agent after test teardown.
    var automaticRefreshStopped = false

    /// Reads the application state again on the main thread if it was unknown at installation.
    ///
    /// Set once, by ``startTimeoutIfInstalledInBackground()``.
    var launchObservation: AnyCancellable?

    /// Whether the installation's state check still waits for a known state, accessed only on `accessQueue`.
    var isLaunchCheckPending = true

    /// Start events held back until their sessions produce telemetry that is accepted for export, oldest first.
    ///
    /// Holds the current session and the sessions it replaced, as their late telemetry still carries their
    /// ids. Bounded by ``maxHeldSessionStarts``. Accessed only on `accessQueue`.
    var pendingSessionStarts: [PendingSessionStart] = []

    let logger: DefaultLogAgent

    /// The center for application lifecycle notifications and the session's reset notifications.
    let notificationCenter: NotificationCenter

    /// Posts the session's reset notifications on `notificationCenter`.
    let resetNotifications: SessionResetNotifications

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


    // MARK: - Initialization

    /// Creates the session management with its first session.
    ///
    /// The session observes the application lifecycle from here on, but it is not refreshed, and so
    /// not rotated, until ``startRefreshing()``.
    ///
    /// - Parameters:
    ///   - sessionsModel: The storage of the sessions.
    ///   - logPoolName: The log pool that the session's logger writes to. A test gives a pool of its own,
    ///     so that other tests cannot change or silence the pool it reads.
    ///   - notificationCenter: The center for lifecycle notifications and the session's reset notifications.
    ///   - applicationActivity: Reads the application state.
    ///   - scheduleDeadline: Schedules the next session limit check.
    required init(
        sessionsModel: SessionsModel = SessionsModel(),
        logPoolName: String = PackageIdentifier.instance(),
        notificationCenter: NotificationCenter = .default,
        applicationActivity: @escaping () -> ApplicationActivity = DefaultSession.currentApplicationActivity,
        scheduleDeadline: @escaping (Date, @escaping () -> Void) -> SessionDeadlineCall? = DefaultSession.scheduleOnMainQueue
    ) {
        self.sessionsModel = sessionsModel
        logger = DefaultLogAgent(poolName: logPoolName, category: "Agent")
        self.notificationCenter = notificationCenter
        self.applicationActivity = applicationActivity
        self.scheduleDeadline = scheduleDeadline
        resetNotifications = SessionResetNotifications(notificationCenter: notificationCenter)

        let queueName = PackageIdentifier.default(named: "sessionAccess")
        accessQueue = DispatchQueue(label: queueName)

        // Initiates session resuming process
        _ = currentSessionId

        // Starts observing for application lifecycle, so a background entry during installation is not missed
        hookToAppLifecycle()
        observeSessionLimitChanges()
    }

    deinit {
        deadlineCall?.cancel()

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
            session.start + maxSessionLength + Self.deadlineTolerance > timestamp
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
            sessionsModel.update(previousSession)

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

    func createSession() -> SessionItem {
        let newSession = SessionItem(
            id: String.uniqueHexIdentifier(ofLength: 32),
            start: Date()
        )

        // Adds new session item into `SessionsModel`
        sessionsModel.append(newSession)

        logger.log(level: .info) {
            "New session with id \(newSession.id) has been created."
        }

        return newSession
    }

    func closeSession() {
        currentSession.closed = true

        let currentSessionId = currentSession.id

        // Updates corresponding item in `SessionsModel`
        sessionsModel.update(currentSession)

        logger.log(level: .info) {
            "Current session (id \(currentSessionId)) has been closed."
        }
    }

    /// Closes the current session, makes a new one current and holds its start event.
    ///
    /// Callers must hold the access queue, and must not post notifications in it. The session list is not
    /// written to storage here: callers call ``saveSessions()`` after they leave the access queue.
    ///
    /// - Parameters:
    ///   - previousSessionId: The new session's `session.previous_id`, if it has one.
    ///   - screenName: The screen name for the new session's start event.
    ///
    /// - Returns: The new current session.
    func replaceCurrentSessionLocked(previousSessionId: String?, screenName: String?) -> SessionItem {
        // Performs the closing of the existing session and creates a fresh new one
        closeSession()
        currentSession = createSession()

        // Reset in-memory last-activity for the new session
        lastActivity = nil

        // The replaced session's start stays held, as its late telemetry can still release it
        holdSessionStart(
            PendingSessionStart(session: currentSession, previousSessionId: previousSessionId, screenName: screenName)
        )

        return currentSession
    }

    /// Writes the session list to storage.
    ///
    /// Call it outside the access queue: `UserDefaults` posts `didChangeNotification` on the writing thread
    /// before the write returns, and an observer of it can look up a session, which takes the access queue.
    func saveSessions() {
        sessionsModel.sync()
    }

    func endSession() {
        accessQueue.sync {
            isTerminating = true
            closeSession()
            scheduleDeadlineLocked()
        }
        // Nothing is posted at termination, so a held did-reset of the initial session is dropped
        resetNotifications.dropHeld()

        // Save changes into cache
        sessionsModel.sync()
    }
}
