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

#if os(iOS) || os(tvOS) || os(visionOS)

    import Foundation
    import Testing
    import UIKit

    @testable import SplunkAgent

    /// The order of the installation's state check and the lifecycle notifications.
    ///
    /// `SplunkRum.install(with:)` builds the session, links it to the agent and only then starts the
    /// state check, so these tests build the session first and start the check separately. Each test
    /// uses its own notification center and application state. Lifecycle notifications are posted on
    /// the main thread, as UIKit posts them.
    @Suite(.serialized)
    struct DefaultSessionLifecycleTests {

        // MARK: - Before the state check starts

        /// An early foreground notification settles the launch check without reading UIKit.
        ///
        /// While an installation off the main thread still runs, the session exists but is not yet linked
        /// to the agent, and its state check has not started.
        @Test
        @MainActor
        func foregroundBeforeStartSettlesLaunchCheck() async {
            let center = NotificationCenter()
            let state = ApplicationActivityStub(.background, unknownOffMainThread: true)
            let session = await QueueTurns.onOwnQueue {
                Self.buildSession(named: "lifecycleBeforeStart", center: center, state: state)
            }
            let sessionId = session.currentSessionId
            let resets = NotificationRecorder(name: DefaultSession.sessionDidResetNotification, center: center)

            center.post(name: UIApplication.didFinishLaunchingNotification, object: nil)
            center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
            center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            await QueueTurns.mainQueueTurn()

            #expect(state.readCount == 0)
            #expect(session.enterBackground == nil)
            #expect(session.currentSessionId == sessionId)
            #expect(resets.postCount == 0)

            // The earlier notification already settled the check. Ignore the stale state snapshot.
            await QueueTurns.onOwnQueue {
                session.startTimeoutIfInstalledInBackground()
            }
            await QueueTurns.mainQueueTurn()

            #expect(session.enterBackground == nil)
            #expect(state.readCount == 0)
        }


        // MARK: - The start of the timeout

        /// A launch notification that comes later still counts the timeout from the start of the session.
        ///
        /// After an installation in a SwiftUI `App.init`, the state is unknown until UIKit posts the
        /// notification.
        @Test
        @MainActor
        func lateLaunchNotificationCountsFromSessionStart() async throws {
            let center = NotificationCenter()
            let state = ApplicationActivityStub(.unknown)
            let session = Self.buildSession(named: "lateLaunchNotification", center: center, state: state)
            session.startTimeoutIfInstalledInBackground()

            // The main-queue read before the application object exists is still unknown
            await QueueTurns.mainQueueTurn()
            #expect(session.enterBackground == nil)

            state.activity = .background
            center.post(name: UIApplication.didFinishLaunchingNotification, object: nil)

            let mark = try #require(session.enterBackground)
            #expect(mark == session.currentSessionStart)
        }

        /// The main-queue read after an installation off the main thread counts from the start of the session.
        @Test
        @MainActor
        func lateMainQueueReadCountsFromSessionStart() async throws {
            let center = NotificationCenter()
            let state = ApplicationActivityStub(.background, unknownOffMainThread: true)
            let session = await QueueTurns.onOwnQueue {
                let session = Self.buildSession(named: "lateMainQueueRead", center: center, state: state)
                session.startTimeoutIfInstalledInBackground()

                return session
            }
            await QueueTurns.mainQueueTurn()

            let mark = try #require(session.enterBackground)
            #expect(mark == session.currentSessionStart)
        }


        // MARK: - Foreground entry before the state is known

        /// A foreground entry implies a prior background stay.
        ///
        /// Activation alone can follow a foreground interruption and leaves the session in place.
        @Test(arguments: [true, false])
        @MainActor
        func launchCheckDistinguishesActivation(entersForeground: Bool) async throws {
            let center = NotificationCenter()
            let state = ApplicationActivityStub(.background, unknownOffMainThread: true)
            let session = QueueTurns.onOwnQueueBlockingCaller {
                let session = Self.buildSession(named: "foregroundBeforeReadExpired", center: center, state: state)

                // The background timeout has passed when the app is opened
                session.testSessionTimeout = 0
                session.startTimeoutIfInstalledInBackground()

                return session
            }
            let launchSessionId = session.currentSessionId
            let resets = NotificationRecorder(name: DefaultSession.sessionDidResetNotification, center: center)

            // The read still waits on the main queue when UIKit posts
            state.activity = entersForeground ? .inactive : .active
            let notification = entersForeground ? UIApplication.willEnterForegroundNotification : UIApplication.didBecomeActiveNotification
            center.post(name: notification, object: nil)

            let currentSessionId = session.currentSessionId
            #expect(session.enterBackground == nil)
            if entersForeground {
                #expect(currentSessionId != launchSessionId)

                // The new session has no link to the expired background launch session.
                let pending = try #require(session.pendingSessionStarts.last)
                #expect(pending.session.id == currentSessionId)
                #expect(pending.previousSessionId == nil)
            }
            else {
                #expect(currentSessionId == launchSessionId)
                #expect(session.pendingSessionStarts.isEmpty)
            }

            // Even a late read reporting background must respect the observed event.
            state.activity = .background
            await QueueTurns.mainQueueTurn()
            #expect(session.enterBackground == nil)
            #expect(resets.postCount == (entersForeground ? 1 : 0))
        }

        /// A foreground entry before the queued read keeps a session younger than the timeout, and the read
        /// that runs afterwards does not mark the session.
        @Test
        @MainActor
        func foregroundBeforeQueuedReadKeepsFreshSession() async {
            let center = NotificationCenter()
            let state = ApplicationActivityStub(.background, unknownOffMainThread: true)
            let session = QueueTurns.onOwnQueueBlockingCaller {
                let session = Self.buildSession(named: "foregroundBeforeReadFresh", center: center, state: state)
                session.startTimeoutIfInstalledInBackground()

                return session
            }
            let sessionId = session.currentSessionId
            let resets = NotificationRecorder(name: DefaultSession.sessionDidResetNotification, center: center)

            state.activity = .inactive
            center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
            #expect(session.enterBackground == nil)

            // Even a late read that sees the background state finds the check decided
            state.activity = .background
            await QueueTurns.mainQueueTurn()

            #expect(session.enterBackground == nil)
            #expect(session.currentSessionId == sessionId)
            #expect(resets.postCount == 0)
        }


        // MARK: - Release

        /// A session that goes away removes its lifecycle observers from the notification center.
        @Test
        @MainActor
        func releasedSessionRemovesLifecycleObservers() {
            let center = ObserverCountingNotificationCenter()
            var session: DefaultSession? = Self.buildSession(
                named: "releasedSession",
                center: center,
                state: ApplicationActivityStub(.active)
            )
            weak var releasedSession = session

            #expect(center.addedObservers.count == 5)
            #expect(center.removedObservers.isEmpty)

            session = nil

            #expect(releasedSession == nil)
            #expect(center.hasRemovedAllAddedObservers)
        }


        // MARK: - Helpers

        /// Builds a session that reads `state`, without starting its state check.
        private static func buildSession(
            named name: String,
            center: NotificationCenter,
            state: ApplicationActivityStub
        ) -> DefaultSession {
            let session = DefaultSessionTestBuilder.build(
                named: "sessionLifecycle.\(name)",
                notificationCenter: center,
                applicationActivity: state.read
            )
            session.testSessionTimeout = 60

            return session
        }
    }

#endif
