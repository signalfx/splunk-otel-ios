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
class DefaultSession: AgentSession {

    // MARK: - Private

    private let accessQueue: DispatchQueue
    private let accessQueueKey = DispatchSpecificKey<Void>()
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
    private(set) var currentSession: SessionItem?
    private var lastActivity: Date?
    var isActivated = false
    var observedActiveBeforeActivation = false

    /// The session whose reset (a rotation or an expiry) has claimed the will-reset notification
    /// and not yet finished.
    ///
    /// Guarded by the access queue. Other callers that rotate or expire the same session see it and
    /// do not post a second will-reset notification.
    var willResetSessionId: String?

    var enterBackground: Date?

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

    /// Whether a foreground entry or an activation came before ``startRefreshing()``, which then handles it.
    ///
    /// Guarded by the access queue.
    var hasDeferredForegroundEntry = false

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

    let logger = DefaultLogAgent(poolName: PackageIdentifier.instance(), category: "Agent")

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
        synchronized { currentSession?.id }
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
        accessQueue.async { [weak self] in
            guard let self, let currentSession else {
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


    // MARK: - Initialization

    /// Creates the session manager.
    ///
    /// With `allowBackgroundSessionCreation` set to `true` (compatibility mode), the first session is created at
    /// activation. With `false` (foreground-aware mode), it is created when the application first becomes active.
    /// `scheduleDeadline` schedules a call to ``deadlineDidPass()`` for a session deadline; returning
    /// `nil` disables deadline calls, leaving the lifecycle checks.
    init(
        sessionsModel: SessionsModel = SessionsModel(),
        allowBackgroundSessionCreation: Bool = false,
        clock: @escaping () -> Date = Date.init,
        idGenerator: @escaping () -> String = { String.uniqueHexIdentifier(ofLength: 32) },
        notificationCenter: NotificationCenter = .default,
        applicationActivity: @escaping () -> ApplicationActivity = DefaultSession.currentApplicationActivity,
        scheduleDeadline: @escaping (Date, @escaping () -> Void) -> SessionDeadlineCall? = DefaultSession
            .scheduleOnMainQueue
    ) {
        self.sessionsModel = sessionsModel
        self.allowBackgroundSessionCreation = allowBackgroundSessionCreation
        self.clock = clock
        self.idGenerator = idGenerator
        self.notificationCenter = notificationCenter
        resetNotifications = SessionResetNotifications(notificationCenter: notificationCenter)
        self.applicationActivity = applicationActivity
        self.scheduleDeadline = scheduleDeadline

        let queueName = PackageIdentifier.default(named: "sessionAccess")
        accessQueue = DispatchQueue(label: queueName)
        accessQueue.setSpecific(key: accessQueueKey, value: ())

        closePersistedSession(at: clock())
        hookToAppLifecycle()
        observeSessionLimitChanges()
    }

    deinit {
        deadlineCall?.cancel()
        lifecycleObservers.forEach(notificationCenter.removeObserver)
    }


    // MARK: - Activation

    /// Starts lifecycle processing after the agent and its event manager are ready.
    ///
    /// Calling this method more than once has no effect. In compatibility mode the session is created here.
    /// In foreground-aware mode ``startRefreshing()`` creates it if the app is active.
    ///
    /// With `waitsForInstall`, as `SplunkRum.install` asks, the created session's notifications wait for
    /// ``releaseInitialSessionNotification()``, and refreshes wait for ``startRefreshing()``. Without it,
    /// both happen at once.
    func activate(waitsForInstall: Bool = false) {
        let screenName = screenNameForSessionStart()
        let result = synchronized { () -> (isFirstActivation: Bool, created: SessionItem?) in
            guard !isActivated else {
                return (false, nil)
            }

            isActivated = true

            guard allowBackgroundSessionCreation else {
                return (true, nil)
            }

            let created = createSessionLocked(at: clock(), previousSessionId: nil, screenName: screenName)

            if waitsForInstall {
                resetNotifications.hold(.init(sessionId: created.id, previousSessionId: nil, transition: .created(created.id)))
            }

            return (true, created)
        }

        guard result.isFirstActivation else {
            return
        }

        if let created = result.created {
            startTimeoutIfActivatedInBackground()

            if !waitsForInstall {
                didCreateSession(created)
            }
        }

        if !waitsForInstall {
            startRefreshing()
        }
    }

    /// Creates the session in foreground-aware mode if the agent is activated and none exists.
    ///
    /// With `requireActive`, the session is created only if the application is active now or became
    /// active before activation.
    func createSessionForActivationIfNeeded(requireActive: Bool = false) {
        let isActive = !requireActive || applicationActivity() == .active
        let timestamp = clock()
        let screenName = screenNameForSessionStart()

        let created = synchronized { () -> SessionItem? in
            guard isActivated, !allowBackgroundSessionCreation, currentSession == nil else {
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

            return createSessionLocked(at: timestamp, previousSessionId: nil, screenName: screenName)
        }

        guard let created else {
            return
        }

        didCreateSession(created)
    }


    // MARK: - Session records

    func createSessionLocked(at timestamp: Date, previousSessionId: String?, screenName: String?) -> SessionItem {
        sessionsModel.purge()

        let newSession = SessionItem(
            id: idGenerator(),
            start: timestamp
        )
        sessionsModel.sessions.append(newSession)
        currentSession = newSession
        lastActivity = nil
        holdSessionStart(PendingSessionStart(session: newSession, previousSessionId: previousSessionId, screenName: screenName))
        sessionsModel.sync()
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

    private func didCreateSession(_ session: SessionItem) {
        postTransitionOnMainThread(.created(session.id))
    }


    // MARK: - Transitions

    /// Posts the public did-reset notification for the transition, then the internal transition notification.
    ///
    /// Both go through ``resetNotifications``, so they are posted on the main thread in the order of the changes.
    func postTransition(_ transition: SessionTransition) {
        resetNotifications.postDidReset(
            .init(sessionId: transition.currentSessionId, previousSessionId: transition.previousSessionId, transition: transition)
        )
    }


    // MARK: - Synchronization

    @discardableResult
    func synchronized<T>(_ block: () -> T) -> T {
        if DispatchQueue.getSpecific(key: accessQueueKey) != nil {
            return block()
        }

        return accessQueue.sync(execute: block)
    }
}
