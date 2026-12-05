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

    /// Starts refreshing the session: the repeating refresh job and a first refresh.
    ///
    /// `SplunkRum.install` calls this method after it has set `SplunkRum.shared` and released the first
    /// session's did-reset notification. Until then nothing rotates the session, so the first did-reset is
    /// posted first, and an observer of any did-reset can read the installed agent. The lifecycle
    /// observers exist from `init`; before this call they only record a background entry and a
    /// foreground entry, and this method handles a recorded foreground entry. Later calls do nothing.
    func startRefreshing() {
        let start = accessQueue.sync { () -> (isFirst: Bool, hadForegroundEntry: Bool) in
            guard !isRefreshing else {
                return (false, false)
            }

            isRefreshing = true
            defer { hasDeferredForegroundEntry = false }

            return (true, hasDeferredForegroundEntry)
        }

        guard start.isFirst else {
            return
        }

        // Start a perpetual check of the session state
        refreshJob = RepeatingJob(
            interval: sessionRefreshInterval,
            tolerance: Self.refreshTolerance,
            block: { [weak self] in
                // We constantly check the situation.
                // If the current state requires it, we create a new session.
                self?.refreshSession()
            }
        )
        .resume()

        // A foreground entry during installation is handled now: a session that stayed in the
        // background for too long is rotated
        if start.hadForegroundEntry {
            handleForegroundEntry()
        }
        else {
            refreshSession()
        }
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

            // Transitioning an application to the foreground
            let foregroundObserver = notificationCenter.addObserver(
                forName: UIApplication.willEnterForegroundNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.returnFromBackground()
            }

            // The application is active. The foreground entry before it has usually cleared the
            // background mark already; this also clears a mark set during a launch whose foreground
            // entry was not observed.
            let activeObserver = notificationCenter.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.returnFromBackground()
            }

            // The application is being terminated
            let terminationObserver = notificationCenter.addObserver(
                forName: UIApplication.willTerminateNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in

                // We need to end current session
                self?.endSession()
            }

            lifecycleObservers += [backgroundObserver, foregroundObserver, activeObserver, terminationObserver]

        #endif
    }


    // MARK: - Lifecycle handlers

    /// Marks the time of the background entry, before ``startRefreshing()`` too.
    ///
    /// An installation off the main thread can finish after the user has left the app; the mark lets
    /// the first refresh or the next foreground entry see how long the session stayed in the background.
    func applicationDidEnterBackground() {
        let timestamp = Date()

        accessQueue.sync {
            enterBackground = timestamp

            // A foreground entry before this one is over; the app is in the background again
            hasDeferredForegroundEntry = false
        }
    }

    /// Rotates a session that stayed in the background for too long, at a foreground entry or an activation.
    ///
    /// An installation's state check that still waits for the state is decided first, as a background
    /// launch: the main thread has not run since the installation, so the app was in the background.
    /// Before ``startRefreshing()`` the entry is only recorded, and that method handles it.
    private func returnFromBackground() {
        settleLaunchCheck(inBackground: true)

        guard !deferForegroundEntry() else {
            return
        }

        handleForegroundEntry()
    }

    /// Records a foreground entry or an activation that comes before ``startRefreshing()``.
    ///
    /// A background stay within the timeout ends here, so the time until ``startRefreshing()`` does not
    /// count toward the timeout. A stay past the timeout stays marked for ``startRefreshing()``.
    ///
    /// - Returns: `true` if the entry is deferred to ``startRefreshing()``.
    private func deferForegroundEntry() -> Bool {
        accessQueue.sync {
            guard !isRefreshing else {
                return false
            }

            hasDeferredForegroundEntry = true

            if !isInBackgroundTooLong() {
                enterBackground = nil
            }

            return true
        }
    }

    /// Refreshes the session after a background stay, then clears the background mark.
    private func handleForegroundEntry() {
        let wasInBackground = accessQueue.sync {
            enterBackground != nil
        }

        guard wasInBackground else {
            return
        }

        refreshSession()

        accessQueue.sync {
            enterBackground = nil
        }
    }


    // MARK: - Installation in the background

    /// Starts the background timeout of the session created at installation if the app is in the background.
    ///
    /// `SplunkRum.install(with:)` calls it once, after it has linked the session to the agent and set
    /// `SplunkRum.shared`, so a refresh that a mark leads to finds the installed agent and its configuration.
    ///
    /// In a scene app, SwiftUI included, UIKit posts no `didEnterBackgroundNotification` for a launch into
    /// the background, so the timeout counts from the start of the session. An app without scenes gets a
    /// background entry after such a launch, and its notification marks the session again.
    ///
    /// The state is known only on the main thread, once the application object exists. When it is unknown
    /// here, as in a SwiftUI `App.init`, which runs before that object exists, or off the main thread, it is
    /// read again on the main thread: at `didFinishLaunchingNotification` and on the main queue. The first of
    /// these reads that knows the state decides; the other does nothing. A foreground entry or an activation
    /// before then decides instead, as a background launch.
    ///
    /// In scene and SwiftUI apps the state is `.background` during a foreground launch too; the foreground
    /// entry or the activation that follows clears the mark.
    func startTimeoutIfInstalledInBackground() {
        #if os(iOS) || os(tvOS) || os(visionOS)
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
    /// the session, not the time of the read. Runs on the main thread: the state reads `.background` only
    /// there, and the second read and the lifecycle notifications are delivered there.
    private func markInBackground() {
        accessQueue.sync {
            guard enterBackground == nil else {
                return
            }

            enterBackground = currentSession.start
        }
    }

    /// Ends a pending state check of the installation, and marks the session if the app is in the background.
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

            return applicationActivity(of: application.applicationState)
        }

        /// Maps an application state; a state that UIKit adds later is `.unknown`.
        static func applicationActivity(of state: UIApplication.State) -> ApplicationActivity {
            switch state {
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
