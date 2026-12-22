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

import Combine
import Foundation

#if os(iOS) || os(tvOS) || os(visionOS)
    import UIKit
#endif

extension DefaultSession {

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
            guard !isActivated, !isTerminating, !automaticRefreshStopped else {
                return (false, nil)
            }

            isActivated = true

            guard allowBackgroundSessionCreation else {
                return (true, nil)
            }

            let created = createSessionLocked(at: clock(), previousSessionId: nil, screenName: screenName)
            isLaunchCheckPending = true

            if waitsForInstall {
                publishCrashSessionIdLocked(created.id)
                resetNotifications.hold(.init(sessionId: created.id, previousSessionId: nil, transition: .created(created.id)))
            }
            else {
                enqueueTransitionLocked(.created(created.id))
            }

            return (true, created)
        }

        guard result.isFirstActivation else {
            return
        }

        if result.created != nil {
            saveSessions()
            startTimeoutIfActivatedInBackground()

            if !waitsForInstall {
                resetNotifications.postQueuedOnMainThread()
            }
        }

        if !waitsForInstall {
            startRefreshing()
        }
    }


    // MARK: - Session refreshes

    /// Starts the session's refreshes: rotations, expiries, deadline calls and creations at activation.
    ///
    /// `SplunkRum.install` calls this method after it has set `SplunkRum.shared` and released the first
    /// session's notifications. Until then nothing rotates or ends the session, so the first did-reset is
    /// posted first, and an observer of any did-reset can read the installed agent. The lifecycle
    /// observers exist from `init`; before this call they only record a background entry, a foreground entry
    /// or an activation.
    ///
    /// In foreground-aware mode the session is created here if the app is active, or became active since
    /// activation; from another thread, on the main queue. Calls before ``activate(waitsForInstall:)`` and
    /// later calls do nothing.
    func startRefreshing() {
        let started = synchronized {
            guard isActivated, !isRefreshing, !isTerminating, !automaticRefreshStopped else {
                return false
            }

            isRefreshing = true
            scheduleDeadlineLocked()
            return true
        }

        guard started else {
            return
        }

        refreshSession()

        guard !allowBackgroundSessionCreation else {
            return
        }

        guard Thread.isMainThread else {
            DispatchQueue.main.async { @MainActor [weak self] in
                self?.finishActivationOnMainActor()
            }
            return
        }

        #if compiler(>=6.0)
            MainActor.assumeIsolated {
                finishActivationOnMainActor()
            }
        #else
            // The Swift 5.9 isolation bridge requires iOS 17. The caller is on the main thread.
            createSessionForActivationIfNeeded(isActive: applicationActivity() == .active)
        #endif
    }

    @MainActor
    private func finishActivationOnMainActor() {
        let activity = applicationActivity()
        createSessionForActivationIfNeeded(isActive: activity == .active)
    }


    // MARK: - Lifecycle handlers

    func applicationDidEnterBackground() {
        let timestamp = clock()

        synchronized {
            observedActiveBeforeActivation = false
            pendingActivationAfterReset = false

            // Only the first background entry of an interval fixes the deadline. UIKit can post this
            // more than once, and background work can keep running afterwards; neither may extend
            // the grace period. An entry before activation counts too: an installation off the main
            // thread can finish after the user has left the app.
            guard enterBackground == nil || hasProvisionalBackgroundEntry else {
                return
            }

            enterBackground = timestamp
            scheduleDeadlineLocked()
        }
    }

    /// Closes a session whose grace period expired while the process was suspended.
    ///
    /// In compatibility mode the expired session is rotated instead. Before ``startRefreshing()`` the entry
    /// is only recorded, and that method handles it.
    func applicationWillEnterForeground() {
        handleForegroundEntry(inferredBackgroundLaunch: true)
    }

    func applicationDidBecomeActive() {
        let wasActivated = synchronized { () -> Bool in
            guard isActivated else {
                observedActiveBeforeActivation = true
                return false
            }

            return true
        }

        guard wasActivated else {
            return
        }

        handleForegroundEntry(inferredBackgroundLaunch: false)
        createSessionForActivationIfNeeded()
    }

    /// Records the completed background interval before a refresh can invoke application observers.
    private func handleForegroundEntry(inferredBackgroundLaunch: Bool) {
        settleLaunchCheck(inBackground: inferredBackgroundLaunch)
        let timestamp = clock()
        synchronized {
            guard enterBackground != nil else {
                return
            }

            if let currentSession, pendingForegroundExpiry == nil {
                let limits = sessionLimits
                let backgroundExpired = isInBackgroundTooLongLocked(at: timestamp, timeout: limits.timeout)
                if backgroundExpired || isSessionTooLongLocked(at: timestamp, limit: limits.maxLength) {
                    pendingForegroundExpiry = ForegroundExpiry(
                        end: expiryEndLocked(of: currentSession, at: timestamp, limits: limits),
                        wasBackgroundTimeout: backgroundExpired
                    )
                }
            }

            enterBackground = nil
            scheduleDeadlineLocked()
        }

        refreshSession()
    }

    func applicationWillTerminate() {
        let timestamp = clock()

        synchronized {
            isTerminating = true
            pendingActivationAfterReset = false
            closeCurrentSessionForTerminationLocked(at: timestamp)
            // Discard an installation notice before persistence can block.
            dropInitialSessionNotification()
        }
        saveSessions()
    }


    // MARK: - Activation in the background

    /// Starts the background timeout of the session that activation created, if the app is in the background.
    ///
    /// ``activate(waitsForInstall:)`` calls it once, after it creates the session in compatibility mode. A mark
    /// can lead to a rotation only after ``startRefreshing()``, when `SplunkRum.shared` is set. Only a session
    /// created at activation, with `allowBackgroundSessionCreation` set to `true`, can be in the background;
    /// with `false` the method does nothing.
    ///
    /// In a scene app, SwiftUI included, UIKit posts no `didEnterBackgroundNotification` for a launch into
    /// the background, so the timeout counts from the start of the session.
    ///
    /// The state is known only on the main thread, once the application object exists. When it is unknown
    /// here, as in a SwiftUI `App.init`, which runs before that object exists, or off the main thread, it is
    /// read again on the main thread: at `didFinishLaunchingNotification` and on the main queue. The first of
    /// these reads that knows the state decides; the other does nothing. If UIKit posts first, a foreground
    /// entry implies a background launch. Activation alone can follow a foreground interruption.
    ///
    /// In scene and SwiftUI apps the state is `.background` during a foreground launch too; the foreground
    /// entry or the activation that follows clears the mark.
    func startTimeoutIfActivatedInBackground() {
        #if os(iOS) || os(tvOS) || os(visionOS)
            guard synchronized({ isLaunchCheckPending }) else {
                return
            }

            switch applicationActivity() {
            case .background:
                settleLaunchCheck(inBackground: true)

            case .unknown:

                // After an installation in `App.init`, UIKit posts the notification; after an installation
                // off the main thread once the launch has ended, only the main queue runs. A read on the
                // main queue before the application object exists is still unknown and is skipped.
                observeLaunchActivity()

            case .active,
                .inactive:
                settleLaunchCheck(inBackground: false)
            }
        #endif
    }

    /// Settles the current compatibility-mode launch check once.
    private func settleLaunchCheck(inBackground: Bool) {
        synchronized {
            guard isLaunchCheckPending else {
                return
            }

            isLaunchCheckPending = false
            guard inBackground, let currentSession, enterBackground == nil else {
                return
            }

            enterBackground = currentSession.start
            hasProvisionalBackgroundEntry = true
            scheduleDeadlineLocked()
        }
    }
}


extension DefaultSession {

    /// Owns the registrations created from the session's notification center.
    struct LifecycleObservers {
        private let center: NotificationCenter
        private let tokens: [NSObjectProtocol]

        init(session: DefaultSession) {
            let center = session.notificationCenter
            self.center = center
            var tokens: [NSObjectProtocol] = []

            func observe(_ name: Notification.Name, using handler: @escaping @Sendable (Notification) -> Void) {
                tokens.append(center.addObserver(forName: name, object: nil, queue: nil, using: handler))
            }

            #if os(iOS) || os(tvOS) || os(visionOS)
                observe(UIApplication.didEnterBackgroundNotification) { [weak session] _ in
                    session?.applicationDidEnterBackground()
                }
                observe(UIApplication.willEnterForegroundNotification) { [weak session] _ in
                    session?.applicationWillEnterForeground()
                }
                observe(UIApplication.didBecomeActiveNotification) { [weak session] _ in
                    session?.applicationDidBecomeActive()
                }
                observe(UIApplication.willTerminateNotification) { [weak session] _ in
                    session?.applicationWillTerminate()
                }
            #endif

            observe(ConfigurationHandler.sessionLimitsDidChangeNotification) { [weak session] _ in
                session?.sessionLimitsDidChange()
            }
            self.tokens = tokens
        }

        func remove() {
            tokens.forEach(center.removeObserver)
        }
    }

    /// The compatibility launch subscription can be cancelled on any thread.
    struct LaunchObservation {
        private let cancellable: AnyCancellable

        init?(session: DefaultSession) {
            #if os(iOS) || os(tvOS) || os(visionOS)
                let center = session.notificationCenter
                let launchEnded = center.publisher(for: UIApplication.didFinishLaunchingNotification)
                    .map { _ in () }
                let mainQueueTurn = Just(()).receive(on: DispatchQueue.main)

                cancellable = launchEnded.merge(with: mainQueueTurn)
                    .compactMap { [weak session] _ in session?.applicationActivity() }
                    .first { $0 != .unknown }
                    .sink { [weak session] activity in
                        session?.settleLaunchCheck(inBackground: activity == .background)
                    }
            #else
                return nil
            #endif
        }

        func cancel() {
            cancellable.cancel()
        }
    }
}
