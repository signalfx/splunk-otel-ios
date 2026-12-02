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
        let start = synchronized { () -> (isFirst: Bool, hadForegroundEntry: Bool) in
            guard isActivated, !isRefreshing else {
                return (false, false)
            }

            isRefreshing = true
            scheduleDeadlineLocked()
            defer { hasDeferredForegroundEntry = false }

            return (true, hasDeferredForegroundEntry)
        }

        guard start.isFirst else {
            return
        }

        // A foreground entry during installation is handled now: an expired session is ended or rotated
        if start.hadForegroundEntry {
            handleForegroundEntry()
        }
        else {
            refreshSession()
        }

        guard !allowBackgroundSessionCreation else {
            return
        }

        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.createSessionForActivationIfNeeded(requireActive: true)
            }
            return
        }

        createSessionForActivationIfNeeded(requireActive: true)
    }


    // MARK: - Application lifecycle

    func hookToAppLifecycle() {
        #if os(iOS) || os(tvOS) || os(visionOS)

            // Transitioning an application to the background
            let backgroundObserver = notificationCenter.addObserver(
                forName: UIApplication.didEnterBackgroundNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.applicationDidEnterBackground()
            }

            // Returning from the background, before the application becomes active
            let foregroundObserver = notificationCenter.addObserver(
                forName: UIApplication.willEnterForegroundNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.applicationWillEnterForeground()
            }

            // The application is active and can represent a user-visible session.
            let activeObserver = notificationCenter.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.applicationDidBecomeActive()
            }

            // The application is being terminated
            let terminationObserver = notificationCenter.addObserver(
                forName: UIApplication.willTerminateNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.applicationWillTerminate()
            }

            lifecycleObservers += [backgroundObserver, foregroundObserver, activeObserver, terminationObserver]

        #endif
    }


    // MARK: - Lifecycle handlers

    func applicationDidEnterBackground() {
        let timestamp = clock()

        synchronized {
            observedActiveBeforeActivation = false
            hasDeferredForegroundEntry = false

            // Only the first background entry of an interval fixes the deadline. UIKit can post this
            // more than once, and background work can keep running afterwards; neither may extend
            // the grace period. An entry before activation counts too: an installation off the main
            // thread can finish after the user has left the app.
            guard enterBackground == nil else {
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
        settleLaunchCheck(inBackground: true)

        guard !deferForegroundEntry() else {
            return
        }

        handleForegroundEntry()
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

        settleLaunchCheck(inBackground: true)

        if !deferForegroundEntry() {
            handleForegroundEntry()
        }

        createSessionForActivationIfNeeded()
    }

    /// Records a foreground entry or an activation that comes before ``startRefreshing()``.
    ///
    /// - Returns: `true` if the entry is deferred to ``startRefreshing()``.
    private func deferForegroundEntry() -> Bool {
        synchronized {
            guard !isRefreshing else {
                return false
            }

            hasDeferredForegroundEntry = true

            return true
        }
    }

    /// Ends or rotates a session whose background timeout passed, then clears the background mark.
    func handleForegroundEntry() {
        refreshSession()

        synchronized {
            enterBackground = nil
            scheduleDeadlineLocked()
        }
    }

    func applicationWillTerminate() {
        let timestamp = clock()

        synchronized {
            isTerminating = true
            closeCurrentSessionForTerminationLocked(at: timestamp)
        }

        // Nothing is posted at termination, so held notifications of the first session are dropped
        dropInitialSessionNotification()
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
    /// these reads that knows the state decides; the other does nothing. A foreground entry or an activation
    /// before then decides instead, as a background launch.
    ///
    /// In scene and SwiftUI apps the state is `.background` during a foreground launch too; the foreground
    /// entry or the activation that follows clears the mark.
    func startTimeoutIfActivatedInBackground() {
        #if os(iOS) || os(tvOS) || os(visionOS)
            guard allowBackgroundSessionCreation else {
                return
            }

            switch applicationActivity() {
            case .background:
                markInBackground()

            case .unknown:
                setLaunchCheckPending(true)

                // After an installation in `App.init`, UIKit posts the notification; after an installation
                // off the main thread once the launch has ended, only the main queue runs. A read on the
                // main queue before the application object exists is still unknown and is skipped.
                let launchEnded = notificationCenter.publisher(for: UIApplication.didFinishLaunchingNotification)
                    .map { _ in () }
                let mainQueueTurn = Just(()).receive(on: DispatchQueue.main)

                launchObservation = launchEnded.merge(with: mainQueueTurn)
                    .compactMap { [weak self] _ in self?.applicationActivity() }
                    .first { $0 != .unknown }
                    .sink { [weak self] activity in
                        self?.settleLaunchCheck(inBackground: activity == .background)
                    }

            case .active,
                .inactive:
                break
            }
        #endif
    }

    /// Marks the session as being in the background since it started, unless a background entry has marked it.
    ///
    /// A read that confirms a background launch can run long after the launch, so the mark is the start of
    /// the session, not the time of the read.
    private func markInBackground() {
        synchronized {
            guard let currentSession, enterBackground == nil else {
                return
            }

            enterBackground = currentSession.start
            scheduleDeadlineLocked()
        }
    }

    /// Sets whether the activation's state check waits for a known state, and returns the previous value.
    @discardableResult
    func setLaunchCheckPending(_ isPending: Bool) -> Bool {
        synchronized {
            let wasPending = isLaunchCheckPending
            isLaunchCheckPending = isPending

            return wasPending
        }
    }

    /// Ends a pending state check of the activation, and marks the session if the app is in the background.
    ///
    /// The read on the main thread and a foreground entry or an activation can all call it; only the first
    /// call after the check started has an effect.
    private func settleLaunchCheck(inBackground: Bool) {
        let wasPending = setLaunchCheckPending(false)

        guard wasPending, inBackground else {
            return
        }

        markInBackground()
    }


    // MARK: - Application activity

    /// Reads the application state.
    ///
    /// `.unknown` off the main thread, where UIKit must not be read, and before the application object
    /// exists, as in a SwiftUI `App.init`.
    static func currentApplicationActivity() -> ApplicationActivity {
        #if os(iOS) || os(tvOS) || os(visionOS)
            applicationActivity(
                onMainThread: Thread.isMainThread,
                sharedApplication: createdSharedApplication
            )
        #else
            .active
        #endif
    }

    #if os(iOS) || os(tvOS) || os(visionOS)

        /// Maps the state of `sharedApplication()`, which is called only when `onMainThread` is `true`.
        static func applicationActivity(
            onMainThread: Bool,
            sharedApplication: () -> UIApplication?
        ) -> ApplicationActivity {
            guard onMainThread else {
                return .unknown
            }

            return applicationActivity(of: sharedApplication())
        }

        /// Maps the state of `application`; no application object yet is `.unknown`.
        ///
        /// Call it on the main thread.
        static func applicationActivity(of application: UIApplication?) -> ApplicationActivity {
            guard let application else {
                return .unknown
            }

            switch application.applicationState {
            case .active:
                return .active

            case .inactive:
                return .inactive

            case .background:
                return .background

            @unknown default:
                return .unknown
            }
        }

        /// The shared application, or `nil` before `UIApplicationMain` creates it.
        ///
        /// A SwiftUI `App.init` runs before then. `UIApplication.shared` is imported as non-optional,
        /// and its state read through `nil` is `0`, which is `.active`. Sending the selector through
        /// the Objective-C runtime keeps `nil` as `nil`.
        private static func createdSharedApplication() -> UIApplication? {
            let applicationClass: AnyObject = UIApplication.self
            let selector = #selector(getter: UIApplication.shared)

            // Sending a selector that the class does not answer would raise, so report no application.
            guard applicationClass.responds(to: selector) else {
                return nil
            }

            return applicationClass.perform(selector)?
                .takeUnretainedValue() as? UIApplication
        }

    #endif
}
