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
import SplunkCommon
import XCTest

@testable import SplunkAgent

// MARK: - Ordered log

/// One ordered record of held and sent `session.start` events, reset notifications and session
/// transitions.
final class SessionLifecycleLog {
    private let lock = NSLock()
    private var storedEntries: [String] = []

    var entries: [String] {
        lock.lock()
        defer { lock.unlock() }
        return storedEntries
    }

    func append(_ entry: String) {
        lock.lock()
        defer { lock.unlock() }
        storedEntries.append(entry)
    }

    func clear() {
        lock.lock()
        defer { lock.unlock() }
        storedEntries.removeAll()
    }
}


// MARK: - Event manager

/// Records each `session.start` event in the shared log and discards everything else.
final class SessionLifecycleEventManager: AgentEventManager {

    private struct DiscardingLogEventProcessor: LogEventProcessor {
        func sendEvent(_: any AgentEvent, completion: @escaping (Bool) -> Void) {
            completion(true)
        }

        func sendEvent(event _: any AgentEvent, immediateProcessing _: Bool, completion: @escaping (Bool) -> Void) {
            completion(true)
        }
    }

    private struct DiscardingTraceProcessor: TraceProcessor {}

    let logEventProcessor: LogEventProcessor = DiscardingLogEventProcessor()
    let traceProcessor: TraceProcessor = DiscardingTraceProcessor()

    private let log: SessionLifecycleLog

    init(log: SessionLifecycleLog) {
        self.log = log
    }

    convenience init(with _: any AgentConfigurationProtocol, agent _: SplunkRum) throws {
        self.init(log: SessionLifecycleLog())
    }

    func publish(data _: any ModuleEventData, metadata _: any ModuleEventMetadata, completion: @escaping (Bool) -> Void) {
        completion(true)
    }

    func sendEvent(_ event: AgentEvent, persistImmediately _: Bool) {
        guard let start = event as? SessionStartEvent else {
            return
        }

        var previous = "-"
        if case let .string(value)? = start.attributes?["session.previous_id"] {
            previous = value
        }

        log.append("start:\(start.sessionId ?? "nil") previous:\(previous)")
    }
}


// MARK: - Fixture

/// A session with an injected clock, app state, notification center and deadline scheduler, owned
/// by an agent whose event manager records `session.start`.
///
/// The helpers set the app state UIKit reports and then post the notification UIKit posts for
/// that change. The session is not activated; each test calls `activate()` when installation
/// would.
final class SessionLifecycleFixture {
    let session: DefaultSession
    let model: SessionsModel
    let clock: DefaultSessionTests.TestClock
    let activity: DefaultSessionTests.TestActivity
    let center: NotificationCenter
    let scheduler: ManualDeadlineScheduler
    let log: SessionLifecycleLog
    let agent: SplunkRum

    private var observers: [NSObjectProtocol] = []

    init(
        activity: ApplicationActivity,
        allowBackgroundSessionCreation: Bool = false,
        sessionTimeout: Double = 900,
        maxSessionLength: Double = 14_400,
        idGenerator: (@Sendable () -> String)? = nil
    ) throws {
        let model = SessionsModel(storage: UserDefaultsStorageTestBuilder.buildCleanStorage(named: UUID().uuidString))
        let clock = DefaultSessionTests.TestClock(now: Date())
        let ids = TestIdGenerator()
        let currentActivity = DefaultSessionTests.TestActivity(activity)
        let center = NotificationCenter()
        let scheduler = ManualDeadlineScheduler()
        let log = SessionLifecycleLog()

        let session = DefaultSession(
            sessionsModel: model,
            allowBackgroundSessionCreation: allowBackgroundSessionCreation,
            clock: { clock.now },
            idGenerator: idGenerator ?? { ids.make() },
            notificationCenter: center,
            applicationActivity: { currentActivity.value },
            scheduleDeadline: { deadline, call in
                scheduler.schedule(at: deadline, run: call)
            }
        )
        session.testSessionTimeout = sessionTimeout
        session.testMaxSessionLength = maxSessionLength

        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: UUID().uuidString)
        let agent = try SplunkRum(
            configurationHandler: ConfigurationHandler(
                for: ConfigurationTestBuilder.buildDefault(),
                apiClient: APIClientTestBuilder.buildError(),
                storage: storage
            ),
            user: DefaultUser(),
            session: session,
            appStateManager: AppStateManager(appStateModel: AppStateModel(storage: storage)),
            sessionSampler: SamplerFactory.alwaysOnSampler()
        )
        session.attachOwner(agent)
        agent.eventManager = SessionLifecycleEventManager(log: log)

        self.session = session
        self.model = model
        self.clock = clock
        self.activity = currentActivity
        self.center = center
        self.scheduler = scheduler
        self.log = log
        self.agent = agent

        observeSessionChanges()
    }

    deinit {
        observers.forEach(center.removeObserver)
    }


    // MARK: - UIKit events

    func enterBackground() {
        activity.value = .background
        post(UIApplication.didEnterBackgroundNotification)
    }

    /// Posts `willEnterForegroundNotification` while the app reports `state`.
    ///
    /// UIKit reports `.background` here when the app returns from the background and `.inactive` on
    /// a scene-based cold launch.
    func enterForeground(reading state: ApplicationActivity = .background) {
        activity.value = state
        post(UIApplication.willEnterForegroundNotification)
        activity.value = .inactive
    }

    func becomeActive() {
        activity.value = .active
        post(UIApplication.didBecomeActiveNotification)
    }

    func resignActive() {
        activity.value = .inactive
        post(UIApplication.willResignActiveNotification)
    }

    func terminate() {
        post(UIApplication.willTerminateNotification)
    }

    /// Runs the deadline calls that are due now, as the main queue would.
    func runDueDeadlines() {
        scheduler.runDue(at: clock.now)
    }

    func post(_ name: Notification.Name) {
        center.post(name: name, object: nil)
    }


    // MARK: - Held starts

    /// The log entries of the held starts, oldest first: `"held:<ID> previous:<previous ID or ->"`.
    ///
    /// With `sessionId`, only that session's held start. The read goes through the session's queue.
    func heldStartEntries(for sessionId: String? = nil) -> [String] {
        Self.heldStartEntries(of: session, for: sessionId)
    }

    private static func heldStartEntries(of session: DefaultSession, for sessionId: String?) -> [String] {
        session.synchronized {
            session.pendingSessionStarts
                .filter { sessionId == nil || $0.session.id == sessionId }
                .map { "held:\($0.session.id) previous:\($0.previousSessionId ?? "-")" }
        }
    }


    // MARK: - Private methods

    /// Logs each reset notification and each transition.
    ///
    /// A reset reads `"<kind>:<object> previous:<userInfo ID> current:<current ID>"`, with `nil` for a
    /// missing object or current session. The `previous:` part appears only if the notification
    /// carries a previous session ID. A transition reads `"created:<ID>"`,
    /// `"rotated:<previous ID or nil>-><ID>"` or `"ended:<ID>"`. Right before a did-reset that names a
    /// session, that session's held start is logged (see ``heldStartEntries(for:)``).
    private func observeSessionChanges() {
        let session = session
        let log = log
        let resets = [
            ("will", DefaultSession.sessionWillResetNotification),
            ("did", DefaultSession.sessionDidResetNotification)
        ]

        observers = resets.map { kind, name in
            // The closure holds the log, not the fixture, and the session weakly: the center holds the closure
            // and the session holds the center
            center.addObserver(forName: name, object: nil, queue: nil) { [weak session] notification in
                let sessionId = notification.object as? String ?? "nil"
                let previousId = notification.userInfo?[DefaultSession.previousSessionIdUserInfoKey] as? String
                let previous = previousId.map { " previous:\($0)" } ?? ""
                // The start is held at creation, so it is logged here, before did-reset. A sent start is
                // logged only after a release: if a regression sent the start at creation again, an extra
                // `start:` entry would appear and the position asserts would fail.
                if kind == "did", let newSessionId = notification.object as? String, let session {
                    Self.heldStartEntries(of: session, for: newSessionId).forEach(log.append)
                }

                log.append("\(kind):\(sessionId)\(previous) current:\(session?.currentSessionId ?? "nil")")
            }
        }

        observers.append(
            center.addObserver(
                forName: DefaultSession.sessionTransitionNotification,
                object: nil,
                queue: nil
            ) { notification in
                switch notification.object as? SessionTransition {
                case let .created(id):
                    log.append("created:\(id)")

                case let .rotated(previous, current):
                    log.append("rotated:\(previous ?? "nil")->\(current)")

                case let .ended(id):
                    log.append("ended:\(id)")

                case nil:
                    break
                }
            }
        )
    }
}
