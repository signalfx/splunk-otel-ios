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
import Foundation
internal import SplunkCommon

/// Manages the current session and the persisted session history.
final class DefaultSession: AgentSession, SessionAttributedActivityTracker, Sendable {

    /// Serializes access to session state, including its observation and timer tokens.
    ///
    /// After initialization all access runs on the serial queue. Its dispatch-specific key allows reentry.
    /// For checked `Sendable`, a `Synchronization.Mutex` needs higher deployment targets and explicit
    /// access to the already-locked state in nested calls. Keep queued activity and accepted telemetry
    /// ordered with synchronous transactions.
    private final class SessionAccess: @unchecked Sendable {

        private let queue = DispatchQueue(label: PackageIdentifier.default(named: "sessionAccess"))
        private let key = DispatchSpecificKey<Void>()
        private var value: State


        init(_ value: State) {
            self.value = value
            queue.setSpecific(key: key, value: ())
        }


        // MARK: - State access

        subscript<T>(path: KeyPath<State, T>) -> T {
            synchronized { value[keyPath: path] }
        }

        subscript<T>(path: WritableKeyPath<State, T>) -> T {
            get { synchronized { value[keyPath: path] } }
            set { synchronized { value[keyPath: path] = newValue } }
        }

        func synchronized<T>(_ block: () -> T) -> T {
            if DispatchQueue.getSpecific(key: key) != nil {
                return block()
            }

            return queue.sync(execute: block)
        }

        func async(_ block: @escaping @Sendable () -> Void) {
            queue.async(execute: block)
        }
    }


    // MARK: - State

    private let state: SessionAccess
    private let sessionsModel: SessionsModel
    let clock: @Sendable () -> Date
    let applicationActivity: @Sendable () -> ApplicationActivity
    let notificationCenter: NotificationCenter
    let allowBackgroundSessionCreation: Bool
    let resetNotifications: SessionResetNotifications

    var replaySessionAvailability: @Sendable () -> Bool {
        { [weak state] in state?[\.currentSession] != nil }
    }

    var crashSessionIdPublisher: (@Sendable (String?) -> Void)? {
        get { state[\.crashSessionIdPublisher] }
        set { state[\.crashSessionIdPublisher] = newValue }
    }

    private(set) var currentSession: SessionItem? {
        get { state[\.currentSession] }
        set { state[\.currentSession] = newValue }
    }


    // MARK: - Computed properties

    var currentSessionLastActivity: Date? {
        state[\.currentSessionLastActivity]
    }

    var currentSessionSnapshot: SessionSnapshot? {
        state[\.currentSessionSnapshot]
    }

    func trackActivity(at date: Date) {
        trackActivity(at: date, expectedSessionId: nil)
    }

    func trackActivity(at date: Date, sessionId: String) {
        trackActivity(at: date, expectedSessionId: sessionId)
    }

    private func trackActivity(at date: Date, expectedSessionId: String?) {
        state.async { [weak self] in
            guard let self, let currentSession,
                expectedSessionId == nil || expectedSessionId == currentSession.id
            else {
                return
            }

            let baseline = state[\.lastActivity] ?? currentSession.start
            state[\.lastActivity] = max(baseline, date)
        }
    }

    func trackAcceptedTelemetry(forSessionId sessionId: String) {
        state.async { [weak self] in
            guard let self, let index = pendingSessionStarts.firstIndex(where: { $0.session.id == sessionId }) else {
                return
            }

            // Claim the start before publishing, which can produce more accepted telemetry.
            let pending = state[\.pendingSessionStarts].remove(at: index)
            publishSessionStart(pending.event)
        }
    }


    // MARK: - Initialization

    /// Creates the session manager.
    ///
    /// The first session starts at activation in compatibility mode and at foreground activation otherwise.
    /// A scheduler returning `nil` leaves lifecycle checks active. Tests can isolate their log pool by name.
    init(
        sessionsModel: SessionsModel = SessionsModel(),
        logPoolName: String = PackageIdentifier.instance(),
        allowBackgroundSessionCreation: Bool = false,
        clock: @escaping @Sendable () -> Date = { Date() },
        idGenerator: @escaping @Sendable () -> String = { String.uniqueHexIdentifier(ofLength: 32) },
        notificationCenter: NotificationCenter = .default,
        applicationActivity: @escaping @Sendable () -> ApplicationActivity = { DefaultSession.currentApplicationActivity() },
        scheduleDeadline: @escaping @Sendable (Date, @escaping @Sendable () -> Void) -> SessionDeadlineCall? = { date, call in
            DefaultSession.scheduleOnMainQueue(at: date, call: call)
        }
    ) {
        self.sessionsModel = sessionsModel
        self.allowBackgroundSessionCreation = allowBackgroundSessionCreation
        self.clock = clock
        self.notificationCenter = notificationCenter
        resetNotifications = SessionResetNotifications(notificationCenter: notificationCenter)
        self.applicationActivity = applicationActivity
        state = SessionAccess(
            State(
                logger: DefaultLogAgent(poolName: logPoolName, category: "Agent"),
                idGenerator: idGenerator,
                scheduleDeadline: scheduleDeadline
            )
        )

        closePersistedSession(at: clock())
        state[\.lifecycleObservers] = LifecycleObservers(session: self)
    }

    deinit {
        state[\.deadlineCall]?.cancel()
        state[\.lifecycleObservers]?.remove()
    }


    // MARK: - Session records

    /// Makes a new session current; callers write the session list with ``saveSessions()`` after the queue.
    func createSessionLocked(at timestamp: Date, previousSessionId: String?, screenName: String?) -> SessionItem {
        sessionsModel.purge()

        let newSession = SessionItem(
            id: state[\.idGenerator](),
            start: timestamp
        )
        sessionsModel.append(newSession)
        currentSession = newSession
        state[\.lastActivity] = nil
        let pending = PendingSessionStart(session: newSession, previousSessionId: previousSessionId, screenName: screenName)
        state[\.pendingSessionStarts] = pendingSessionStarts(afterHolding: pending)
        scheduleDeadlineLocked()

        logger.log(level: .info) {
            "New session with id \(newSession.id) has been created."
        }

        return newSession
    }

    /// Closes history and keeps the record current only for termination telemetry.
    func finishCurrentSessionLocked(at timestamp: Date, keepingCurrent: Bool) -> SessionItem? {
        guard var session = currentSession else {
            return nil
        }

        session.close(at: timestamp)
        sessionsModel.update(session)
        currentSession = keepingCurrent ? session : nil
        if !keepingCurrent {
            state[\.lastActivity] = nil
        }
        scheduleDeadlineLocked()
        return session
    }


    // MARK: - Synchronization

    @discardableResult
    func synchronized<T>(_ block: () -> T) -> T {
        state.synchronized(block)
    }
}


extension DefaultSession {

    // MARK: - State access

    // Keep multi-field changes inside one synchronized block. The projections also
    // serialize individual accesses made during setup, teardown and tests.

    /// Cancels the pending deadline while its caller holds the session queue.
    func cancelDeadlineCallLocked() {
        state[\.deadlineCall]?.cancel()
        state[\.deadlineCall] = nil
    }

    /// When a deadline call last ran.
    var lastDeadlineCallRun: Date? {
        get { state[\.lastDeadlineCallRun] }
        set { state[\.lastDeadlineCallRun] = newValue }
    }

    var isActivated: Bool {
        get { state[\.isActivated] }
        set { state[\.isActivated] = newValue }
    }

    var observedActiveBeforeActivation: Bool {
        get { state[\.observedActiveBeforeActivation] }
        set { state[\.observedActiveBeforeActivation] = newValue }
    }

    /// The session whose reset owns the transition through did-reset delivery.
    var willResetSessionId: String? {
        get { state[\.willResetSessionId] }
        set { state[\.willResetSessionId] = newValue }
    }

    /// Whether the app became active while a reset was being delivered.
    var pendingActivationAfterReset: Bool {
        get { state[\.pendingActivationAfterReset] }
        set { state[\.pendingActivationAfterReset] = newValue }
    }

    var enterBackground: Date? {
        get { state[\.enterBackground] }
        set { state[\.enterBackground] = newValue }
    }

    var hasProvisionalBackgroundEntry: Bool {
        get { state[\.hasProvisionalBackgroundEntry] }
        set { state[\.hasProvisionalBackgroundEntry] = newValue }
    }

    /// Retains the launch check and cancels any replaced subscription outside the queue.
    func observeLaunchActivity() {
        var observation = LaunchObservation(session: self)
        synchronized { swap(&observation, &state[\.launchObservation]) }
        observation?.cancel()
    }

    var isLaunchCheckPending: Bool {
        get { state[\.isLaunchCheckPending] }
        set { state[\.isLaunchCheckPending] = newValue }
    }

    /// Whether rotations, deadlines and session creation at activation can run.
    var isRefreshing: Bool {
        get { state[\.isRefreshing] }
        set { state[\.isRefreshing] = newValue }
    }

    /// An expiry from a completed background stay that has yet to be handled.
    var pendingForegroundExpiry: ForegroundExpiry? {
        get { state[\.pendingForegroundExpiry] }
        set { state[\.pendingForegroundExpiry] = newValue }
    }

    /// Prevents automatic refreshes on a retained agent after test teardown.
    var automaticRefreshStopped: Bool {
        get { state[\.automaticRefreshStopped] }
        set { state[\.automaticRefreshStopped] = newValue }
    }

    /// Whether this session received the platform's termination notification.
    var isTerminating: Bool {
        get { state[\.isTerminating] }
        set { state[\.isTerminating] = newValue }
    }

    /// Snapshot of the starts held until the corresponding sessions produce accepted telemetry.
    var pendingSessionStarts: [PendingSessionStart] {
        state[\.pendingSessionStarts]
    }

    func resetPendingSessionStartsForTests() {
        state[\.pendingSessionStarts] = []
    }

    var testSessionTimeout: Double? {
        get { state[\.testSessionTimeout] }
        set { state[\.testSessionTimeout] = newValue }
    }

    var testMaxSessionLength: Double? {
        get { state[\.testMaxSessionLength] }
        set { state[\.testMaxSessionLength] = newValue }
    }

    /// Links the weak owner during agent installation, before activation.
    func attachOwner(_ owner: SplunkRum) {
        synchronized {
            state[\.owner] = owner
            state[\.currentScreenName] = owner.currentScreenName
        }
    }

    /// Captures the screen from the holder also used by runtime attributes.
    func screenNameForSessionStart() -> String? {
        let holder = synchronized { state[\.owner] == nil ? nil : state[\.currentScreenName] }
        return holder?.get()
    }

    /// Requests immediate persistence because the session's first telemetry may already be on disk.
    private func publishSessionStart(_ event: SessionStartEvent) {
        guard let eventManager = state[\.owner]?.eventManager else {
            logger.log(level: .error) {
                "Could not send a session start event. Agent's event manager is not yet initialized."
            }
            return
        }

        eventManager.sendEvent(event, persistImmediately: true)
    }

    var configuredSessionLimits: (timeout: TimeInterval?, maxLength: TimeInterval?) {
        let configuration = state[\.owner]?.agentConfiguration
        return (configuration?.sessionTimeout, configuration?.maxSessionLength)
    }

    var backgroundEntryRevision: UInt {
        state[\.backgroundEntryRevision]
    }

    /// A history snapshot for timestamp attribution.
    var sessionHistory: [SessionItem] {
        sessionsModel.sessions
    }

    /// Writes storage outside the session queue so UserDefaults observers can read the session.
    func saveSessions() {
        sessionsModel.sync()
    }

    func closePersistedSession(at timestamp: Date) {
        if sessionsModel.prepareForSessionStartup(at: timestamp) != nil {
            saveSessions()
        }
    }

    func takeSessionHistoryReadFailure() -> Error? {
        sessionsModel.takeReadFailure()
    }

    /// The logging agent delegates to the shared, synchronized logging infrastructure.
    var logger: DefaultLogAgent {
        state[\.logger]
    }

    /// Stores the next deadline call while its caller holds the session queue.
    func setDeadlineCallLocked(at date: Date, call: @escaping @Sendable () -> Void) {
        state[\.deadlineCall] = state[\.scheduleDeadline](date, call)
    }
}
