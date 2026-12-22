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
    struct DefaultSessionLaunchCheckTests {

        // MARK: - Before the state check starts

        /// Lifecycle notifications before the state check starts neither read the state nor mark the session.
        ///
        /// While an installation off the main thread still runs, the session exists but is not yet linked
        /// to the agent, and its state check has not started.
        @Test
        @MainActor
        func lifecycleBeforeStartChangesNothing() async {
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

            // The installation starts the check once it has set up the agent. The caller is blocked, so the
            // check's read on the main queue runs after the whole installation, not between its steps.
            QueueTurns.onOwnQueueBlockingCaller {
                DefaultSessionTestBuilder.activateDiscardingCreation(session)
            }
            await QueueTurns.mainQueueTurn()

            #expect(session.enterBackground != nil)
            #expect(state.readCount == 2)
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
            DefaultSessionTestBuilder.activateDiscardingCreation(session)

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
                DefaultSessionTestBuilder.activateDiscardingCreation(session)

                return session
            }
            await QueueTurns.mainQueueTurn()

            let mark = try #require(session.enterBackground)
            #expect(mark == session.currentSessionStart)
        }


        // MARK: - Foreground entry before the state is known

        /// Foreground entry can expire a background launch session before the queued state read.
        ///
        /// After a background launch with an installation off the main thread, the process can be
        /// suspended before the main queue runs the read. Activation alone can also follow an interruption.
        @Test(arguments: [true, false])
        @MainActor
        func launchCheckDistinguishesActivation(entersForeground: Bool) async throws {
            let center = NotificationCenter()
            let state = ApplicationActivityStub(.background, unknownOffMainThread: true)
            let session = QueueTurns.onOwnQueueBlockingCaller {
                let session = Self.buildSession(named: "foregroundBeforeReadExpired", center: center, state: state)

                // The background timeout has passed when the app is opened
                session.testSessionTimeout = 0
                DefaultSessionTestBuilder.activateDiscardingCreation(session)

                return session
            }
            let launchSessionId = session.currentSessionId
            let resets = NotificationRecorder(name: DefaultSession.sessionDidResetNotification, center: center)

            // The read still waits on the main queue when UIKit posts
            state.activity = .inactive
            let originalPendingStarts = session.pendingSessionStarts.map(\.session.id)

            let notification = entersForeground ? UIApplication.willEnterForegroundNotification : UIApplication.didBecomeActiveNotification

            center.post(name: notification, object: nil)

            let newSessionId = session.currentSessionId
            let expectedResets = entersForeground ? 1 : 0
            #expect(resets.postCount == expectedResets)
            #expect(session.enterBackground == nil)

            if entersForeground {
                #expect(newSessionId != launchSessionId)

                // The new session holds its start event, with no link to the background launch session
                let pending = try #require(session.pendingSessionStarts.last)
                #expect(pending.session.id == newSessionId)
                #expect(pending.previousSessionId == nil)
            }
            else {
                #expect(newSessionId == launchSessionId)
                #expect(session.pendingSessionStarts.map(\.session.id) == originalPendingStarts)
            }

            // The queued read finds the check decided
            await QueueTurns.mainQueueTurn()
            #expect(session.enterBackground == nil)
            #expect(resets.postCount == expectedResets)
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
                DefaultSessionTestBuilder.activateDiscardingCreation(session)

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

            // The four lifecycle observers and the session limits observer
            #expect(center.addedObserverCount == 5)
            #expect(center.removedObserverCount == 0)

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
                applicationActivity: { state.read() }
            )
            session.testSessionTimeout = 60

            return session
        }
    }

#endif
