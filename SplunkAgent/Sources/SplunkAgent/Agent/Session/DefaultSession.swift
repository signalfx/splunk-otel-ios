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

/// Manages the current session and the persisted session history.
class DefaultSession: AgentSession, SessionAttributedActivityTracker {

    // MARK: - Private

    /// The existing serial queue owns both the current record and the surrounding session transaction.
    private let currentRecord: CurrentRecord
    /// The session queue owns this publisher, which must never call back into the agent.
    var crashSessionIdPublisher: (@Sendable (String?) -> Void)?
    let clock: () -> Date
    private let idGenerator: () -> String
    let applicationActivity: () -> ApplicationActivity

    let notificationCenter: NotificationCenter
    var lifecycleObservers: [NSObjectProtocol] = []
    let scheduleDeadline: (Date, @escaping () -> Void) -> SessionDeadlineCall?

    /// The pending call for the current session's next deadline.
    ///
    /// Guarded by the access queue.
    var deadlineCall: SessionDeadlineCall?

    /// When a deadline call last ran.
    ///
    /// Guarded by the access queue.
    var lastDeadlineCallRun: Date?

    var sessionsModel: SessionsModel


    private(set) var currentSession: SessionItem? {
        get { currentRecord.item }
        set { currentRecord.item = newValue }
    }

    private var lastActivity: Date?
    var isActivated = false
    var observedActiveBeforeActivation = false

    /// The session whose reset owns the transition.
    ///
    /// An expiry keeps the claim until did-reset is delivered. Guarded by the access queue.
    var willResetSessionId: String?

    /// Whether the app became active while a reset was being delivered.
    var pendingActivationAfterReset = false

    var enterBackground: Date? {
        didSet {
            backgroundEntryRevision &+= 1
            hasProvisionalBackgroundEntry = false
        }
    }

    private(set) var backgroundEntryRevision: UInt = 0
    var hasProvisionalBackgroundEntry = false

    /// Reads the application state again on the main thread if it was unknown at activation.
    ///
    /// Set once, by ``startTimeoutIfActivatedInBackground()``.
    var launchObservation: AnyCancellable?

    /// Whether the activation's state check still waits for a known state.
    ///
    /// Guarded by the access queue.
    var isLaunchCheckPending = false

    /// Whether rotations, expiries, deadline calls and creations at activation run; see ``startRefreshing()``.
    ///
    /// Guarded by the access queue.
    var isRefreshing = false

    /// The expiry of a completed background stay that has not yet been processed.
    var pendingForegroundExpiry: ForegroundExpiry?

    /// Prevents automatic refreshes on a retained agent after test teardown.
    var automaticRefreshStopped = false

    /// Whether the agent has received `UIApplication.willTerminateNotification`.
    ///
    /// iOS does not post it for most terminations (a kill while suspended, a crash, an app update),
    /// so this means the agent was told the app is terminating, not that the process cannot end
    /// without it. It is kept in memory only and never reset, because the process exits. Guarded by
    /// the access queue.
    var isTerminating = false

    let allowBackgroundSessionCreation: Bool

    /// Start events held back until their sessions produce telemetry that is accepted for export, oldest first.
    ///
    /// Holds the current session and the sessions it replaced, as their late telemetry still carries their
    /// ids. Bounded by ``maxHeldSessionStarts``. Accessed only on `accessQueue`.
    var pendingSessionStarts: [PendingSessionStart] = []

    let logger: DefaultLogAgent

    /// Posts the reset notifications in the order of the session changes, on `notificationCenter`.
    let resetNotifications: SessionResetNotifications


    // MARK: - Test support

    var testSessionTimeout: Double?
    var testMaxSessionLength: Double?


    // MARK: - Public

    /// The agent instance to which the session belongs.
    unowned var owner: SplunkRum?


    // MARK: - Computed properties

    var currentSessionId: String? {
        currentSession?.id
    }

    /// A synchronous reader for Replay that cannot access or retain the session manager.
    var replaySessionAvailability: @Sendable () -> Bool {
        { [weak currentRecord] in currentRecord?.item != nil }
    }

    var currentSessionItem: SessionItem? {
        synchronized { currentSession }
    }

    var currentSessionStart: Date? {
        synchronized { currentSession?.start }
    }

    var currentSessionLastActivity: Date? {
        synchronized {
            guard let currentSession else {
                return nil
            }

            return lastActivity ?? currentSession.start
        }
    }

    var currentSessionSnapshot: SessionSnapshot? {
        synchronized {
            guard let currentSession else {
                return nil
            }

            return SessionSnapshot(session: currentSession, lastActivity: lastActivity ?? currentSession.start)
        }
    }

    func trackActivity(at date: Date) {
        trackActivity(at: date, expectedSessionId: nil)
    }

    func trackActivity(at date: Date, sessionId: String) {
        trackActivity(at: date, expectedSessionId: sessionId)
    }

    private func trackActivity(at date: Date, expectedSessionId: String?) {
        currentRecord.queue.async { [weak self] in
            guard let self, let currentSession,
                expectedSessionId == nil || expectedSessionId == currentSession.id
            else {
                return
            }

            let baseline = lastActivity ?? currentSession.start
            lastActivity = max(baseline, date)
        }
    }

    func trackAcceptedTelemetry(forSessionId sessionId: String) {
        currentRecord.queue.async { [weak self] in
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


    // MARK: - Initialization

    /// Creates the session manager.
    ///
    /// With `allowBackgroundSessionCreation` set to `true` (compatibility mode), the first session is created at
    /// activation. With `false` (foreground-aware mode), it is created when the application first becomes active.
    /// `scheduleDeadline` schedules a call to ``deadlineDidPass()`` for a session deadline; returning
    /// `nil` disables deadline calls, leaving the lifecycle checks. `logPoolName` is the logger's log pool: a
    /// test gives a pool of its own, so that other tests cannot change or silence the pool it reads.
    init(
        sessionsModel: SessionsModel = SessionsModel(),
        logPoolName: String = PackageIdentifier.instance(),
        allowBackgroundSessionCreation: Bool = false,
        clock: @escaping () -> Date = Date.init,
        idGenerator: @escaping () -> String = { String.uniqueHexIdentifier(ofLength: 32) },
        notificationCenter: NotificationCenter = .default,
        applicationActivity: @escaping () -> ApplicationActivity = DefaultSession.currentApplicationActivity,
        scheduleDeadline: @escaping (Date, @escaping () -> Void) -> SessionDeadlineCall? = DefaultSession
            .scheduleOnMainQueue
    ) {
        self.sessionsModel = sessionsModel
        logger = DefaultLogAgent(poolName: logPoolName, category: "Agent")
        self.allowBackgroundSessionCreation = allowBackgroundSessionCreation
        self.clock = clock
        self.idGenerator = idGenerator
        self.notificationCenter = notificationCenter
        resetNotifications = SessionResetNotifications(notificationCenter: notificationCenter)
        self.applicationActivity = applicationActivity
        self.scheduleDeadline = scheduleDeadline

        currentRecord = CurrentRecord(queueName: PackageIdentifier.default(named: "sessionAccess"))

        closePersistedSession(at: clock())
        hookToAppLifecycle()
        observeSessionLimitChanges()
    }

    deinit {
        deadlineCall?.cancel()
        lifecycleObservers.forEach(notificationCenter.removeObserver)
    }


    // MARK: - Activation

    /// Creates the session in foreground-aware mode if the agent is activated and none exists.
    ///
    /// With `requireActive`, the session is created only if the application is active now or became
    /// active before activation.
    /// When finishing an expiry, only an activation recorded while it owned the reset can create a session.
    func createSessionForActivationIfNeeded(requireActive: Bool = false, finishingExpiryOf expiredId: String? = nil) {
        let isActive = !requireActive || applicationActivity() == .active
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


    // MARK: - Session records

    /// Makes a new session current; callers write the session list with ``saveSessions()`` after the queue.
    func createSessionLocked(at timestamp: Date, previousSessionId: String?, screenName: String?) -> SessionItem {
        sessionsModel.purge()

        let newSession = SessionItem(
            id: idGenerator(),
            start: timestamp
        )
        sessionsModel.append(newSession)
        currentSession = newSession
        lastActivity = nil
        holdSessionStart(PendingSessionStart(session: newSession, previousSessionId: previousSessionId, screenName: screenName))
        scheduleDeadlineLocked()

        logger.log(level: .info) {
            "New session with id \(newSession.id) has been created."
        }

        return newSession
    }

    func closeCurrentSessionLocked(at timestamp: Date) {
        guard let session = storeEndOfCurrentSessionLocked(at: timestamp) else {
            return
        }

        currentSession = nil
        lastActivity = nil
        scheduleDeadlineLocked()

        let sessionId = session.id
        logger.log(level: .info) {
            "Current session (id \(sessionId)) has been closed."
        }
    }

    /// Stores the end of the current session and keeps it current.
    ///
    /// Termination telemetry from observers that run after this one still carries the session ID.
    func closeCurrentSessionForTerminationLocked(at timestamp: Date) {
        guard let session = storeEndOfCurrentSessionLocked(at: timestamp) else {
            return
        }

        currentSession = session
        scheduleDeadlineLocked()

        let sessionId = session.id
        logger.log(level: .info) {
            "Current session (id \(sessionId)) has been closed at termination."
        }
    }


    // MARK: - Synchronization

    @discardableResult
    func synchronized<T>(_ block: () -> T) -> T {
        currentRecord.synchronized(block)
    }
}
