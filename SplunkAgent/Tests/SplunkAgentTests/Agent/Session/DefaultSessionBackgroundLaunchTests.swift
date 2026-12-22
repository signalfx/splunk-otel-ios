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

    /// The background timeout of a session that the agent creates during a launch into the background.
    ///
    /// Each test uses its own notification center and application state, so it does not see the
    /// lifecycle of the test process. Lifecycle notifications are posted on the main thread, as UIKit
    /// posts them.
    @Suite(.serialized)
    struct DefaultSessionBackgroundLaunchTests {

        // MARK: - Installation with a known state

        @Test
        @MainActor
        func backgroundAtInstallStartsTimeout() throws {
            let center = NotificationCenter()
            let state = ApplicationActivityStub(.background)

            let session = Self.buildSession(named: "backgroundAtInstall", center: center, state: state)

            let mark = try #require(session.enterBackground)
            #expect(mark == session.currentSessionStart)

            // The state was known, so the end of the launch is not observed
            center.post(name: UIApplication.didFinishLaunchingNotification, object: nil)
            #expect(session.enterBackground == mark)
            #expect(state.readCount == 1)
        }

        @Test(arguments: [ApplicationActivity.active, .inactive])
        @MainActor
        func foregroundAtInstallIgnoresLaunch(activity: ApplicationActivity) {
            let center = NotificationCenter()
            let state = ApplicationActivityStub(activity)
            let session = Self.buildSession(named: "foregroundAtInstall", center: center, state: state)

            #expect(session.enterBackground == nil)

            state.activity = .background
            center.post(name: UIApplication.didFinishLaunchingNotification, object: nil)

            #expect(session.enterBackground == nil)
            #expect(state.readCount == 1)
        }


        // MARK: - Installation with an unknown state

        /// A SwiftUI `App.init` runs before the application object exists, so the state is unknown.
        @Test
        @MainActor
        func unknownAtInstallStartsTimeoutAtLaunch() throws {
            let center = NotificationCenter()
            let state = ApplicationActivityStub(.unknown)
            let session = Self.buildSession(named: "unknownThenBackground", center: center, state: state)

            #expect(session.enterBackground == nil)

            state.activity = .background
            center.post(name: UIApplication.didFinishLaunchingNotification, object: nil)

            let mark = try #require(session.enterBackground)
            #expect(mark == session.currentSessionStart)
        }

        @Test
        @MainActor
        func unknownAtInstallThenForegroundLaunch() {
            let center = NotificationCenter()
            let state = ApplicationActivityStub(.unknown)
            let session = Self.buildSession(named: "unknownThenInactive", center: center, state: state)

            state.activity = .inactive
            center.post(name: UIApplication.didFinishLaunchingNotification, object: nil)

            #expect(session.enterBackground == nil)
        }

        /// A background entry marks the session when it happens; the launch check that confirms the
        /// background afterwards does not move that mark back to the start of the session.
        @Test
        @MainActor
        func backgroundEntryBeforeLaunchCheckKeepsEntryTime() throws {
            let center = NotificationCenter()
            let state = ApplicationActivityStub(.unknown)
            let session = Self.buildSession(named: "entryBeforeLaunchCheck", center: center, state: state)
            let sessionStart = try #require(session.currentSessionStart)

            Thread.sleep(forTimeInterval: 0.01)
            center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            let entryTime = try #require(session.enterBackground)
            #expect(entryTime > sessionStart)

            state.activity = .background
            center.post(name: UIApplication.didFinishLaunchingNotification, object: nil)

            #expect(session.enterBackground == entryTime)
        }

        @Test
        @MainActor
        func launchIsObservedOnlyOnce() {
            let center = NotificationCenter()
            let state = ApplicationActivityStub(.unknown)
            let session = Self.buildSession(named: "launchObservedOnce", center: center, state: state)

            state.activity = .inactive
            center.post(name: UIApplication.didFinishLaunchingNotification, object: nil)
            #expect(state.readCount == 2)

            // The observation ended with the first notification, so a second one is not read
            state.activity = .background
            center.post(name: UIApplication.didFinishLaunchingNotification, object: nil)

            #expect(session.enterBackground == nil)
            #expect(state.readCount == 2)
        }


        /// A read on the main queue before the application object exists is unknown; the launch
        /// notification still decides afterwards.
        @Test
        @MainActor
        func unknownMainQueueReadWaitsForLaunch() async {
            let center = NotificationCenter()
            let state = ApplicationActivityStub(.unknown)
            let session = Self.buildSession(named: "unknownMainQueueRead", center: center, state: state)

            await QueueTurns.mainQueueTurn()
            #expect(state.readCount == 2)
            #expect(session.enterBackground == nil)

            state.activity = .background
            center.post(name: UIApplication.didFinishLaunchingNotification, object: nil)
            #expect(session.enterBackground != nil)

            // The observation ended with the first known state
            center.post(name: UIApplication.didFinishLaunchingNotification, object: nil)
            #expect(state.readCount == 3)
        }


        // MARK: - Installation off the main thread after the launch

        /// A cross-platform framework installs off the main thread once the launch has ended, so no
        /// launch notification follows; the state is read on the main queue instead.
        @Test
        @MainActor
        func offMainInstallInBackgroundStartsTimeout() async {
            let center = NotificationCenter()
            let state = ApplicationActivityStub(.background, unknownOffMainThread: true)
            let session = await QueueTurns.onOwnQueue {
                Self.buildSession(named: "offMainBackground", center: center, state: state)
            }

            await QueueTurns.mainQueueTurn()

            #expect(session.enterBackground != nil)
            #expect(state.readCount == 2)
        }

        @Test
        @MainActor
        func offMainInstallWhileActiveLeavesNoMark() async {
            let center = NotificationCenter()
            let state = ApplicationActivityStub(.active, unknownOffMainThread: true)
            let session = await QueueTurns.onOwnQueue {
                Self.buildSession(named: "offMainActive", center: center, state: state)
            }

            await QueueTurns.mainQueueTurn()

            #expect(session.enterBackground == nil)
            #expect(state.readCount == 2)
        }

        /// The launch notification and the main queue both read the state; only the first one does.
        @Test
        @MainActor
        func launchAndMainQueueReadMarkOnce() async throws {
            let center = NotificationCenter()
            let state = ApplicationActivityStub(.background, unknownOffMainThread: true)
            let session = await QueueTurns.onOwnQueue {
                Self.buildSession(named: "launchAndMainQueue", center: center, state: state)
            }

            center.post(name: UIApplication.didFinishLaunchingNotification, object: nil)
            let mark = try #require(session.enterBackground)

            await QueueTurns.mainQueueTurn()
            center.post(name: UIApplication.didFinishLaunchingNotification, object: nil)

            #expect(session.enterBackground == mark)
            #expect(state.readCount == 2)
        }


        // MARK: - Foreground launch in a scene app

        /// A foreground launch in a scene app keeps its session.
        ///
        /// In scene and SwiftUI apps the state is `.background` during a foreground launch too, at
        /// installation in `application(_:didFinishLaunchingWithOptions:)` or at the end of the launch
        /// after an installation in `App.init`. UIKit posts the foreground entry about 30 ms later; any
        /// time under the background timeout behaves the same.
        @Test(arguments: [ApplicationActivity.background, .unknown])
        @MainActor
        func sceneForegroundLaunchKeepsSession(atInstall activity: ApplicationActivity) {
            let center = NotificationCenter()
            let state = ApplicationActivityStub(activity)
            let session = Self.buildSession(named: "sceneForegroundLaunch", center: center, state: state)
            let sessionId = session.currentSessionId

            state.activity = .background
            center.post(name: UIApplication.didFinishLaunchingNotification, object: nil)
            #expect(session.enterBackground != nil)

            let resets = NotificationRecorder(name: DefaultSession.sessionDidResetNotification, center: center)
            state.activity = .inactive
            center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
            center.post(name: UIApplication.didBecomeActiveNotification, object: nil)

            #expect(session.enterBackground == nil)
            #expect(session.currentSessionId == sessionId)
            #expect(resets.postCount == 0)

            // No new session holds a start event to send
            #expect(session.pendingSessionStarts.isEmpty)
        }

        @Test
        @MainActor
        func activationClearsMarkWithoutForegroundEntry() {
            let center = NotificationCenter()
            let state = ApplicationActivityStub(.background)
            let session = Self.buildSession(named: "activationClearsMark", center: center, state: state)
            let sessionId = session.currentSessionId

            #expect(session.enterBackground != nil)

            let resets = NotificationRecorder(name: DefaultSession.sessionDidResetNotification, center: center)
            state.activity = .active
            center.post(name: UIApplication.didBecomeActiveNotification, object: nil)

            #expect(session.enterBackground == nil)
            #expect(session.currentSessionId == sessionId)
            #expect(resets.postCount == 0)
            #expect(session.pendingSessionStarts.isEmpty)
        }


        // MARK: - Opening the app after the timeout

        @Test
        @MainActor
        func expiredLaunchSessionRotatesWhenOpened() throws {
            let center = NotificationCenter()
            let state = ApplicationActivityStub(.unknown)
            let session = Self.buildSession(named: "expiredLaunchSession", center: center, state: state)
            let launchSessionId = session.currentSessionId

            state.activity = .background
            center.post(name: UIApplication.didFinishLaunchingNotification, object: nil)

            // The app stays in the background longer than the background timeout
            let mark = try #require(session.enterBackground)
            session.enterBackground = mark.addingTimeInterval(-(session.sessionTimeout + 1))

            let resets = NotificationRecorder(name: DefaultSession.sessionDidResetNotification, center: center)
            state.activity = .inactive
            center.post(name: UIApplication.willEnterForegroundNotification, object: nil)

            let newSessionId = session.currentSessionId
            #expect(newSessionId != launchSessionId)
            #expect(resets.postCount == 1)
            #expect(session.enterBackground == nil)

            // The new session holds its start event, with no link to the background launch session
            let pending = try #require(session.pendingSessionStarts.last)
            #expect(pending.session.id == newSessionId)
            #expect(pending.previousSessionId == nil)
        }


        // MARK: - Reading the state

        @Test
        func offMainReadDoesNotTouchUIKit() {
            var askedForApplication = false

            let activity = DefaultSession.applicationActivity(onMainThread: false) {
                askedForApplication = true
                return nil
            }

            #expect(activity == .unknown)
            #expect(!askedForApplication)
        }

        /// An installation off the main thread reads the state as unknown, without UIKit.
        @Test
        @MainActor
        func offMainInstallReadsUnknown() async {
            let (session, activity, onMainThread) = await QueueTurns.onOwnQueue {
                (
                    Self.buildSession(named: "offMainInstall", center: NotificationCenter()),
                    DefaultSession.currentApplicationActivity(),
                    Thread.isMainThread
                )
            }

            #expect(!onMainThread)
            #expect(activity == .unknown)
            #expect(session.enterBackground == nil)
        }

        @Test(arguments: [
            (UIApplication.State.active, ApplicationActivity.active),
            (.inactive, .inactive),
            (.background, .background)
        ])
        func applicationStateMapsToActivity(state: UIApplication.State, expected: ApplicationActivity) {
            #expect(DefaultSession.applicationActivity(of: state) == expected)
        }

        @Test
        func futureApplicationStateReadsUnknown() throws {
            let futureState = try #require(UIApplication.State(rawValue: 99))

            #expect(DefaultSession.applicationActivity(of: futureState) == .unknown)
        }

        @Test
        func noApplicationObjectReadsUnknown() {
            #expect(DefaultSession.applicationActivity(onMainThread: true) { nil } == .unknown)
        }

        /// The test process has no application object, as a SwiftUI `App.init` has none.
        @Test(.enabled(if: Bundle.main.bundleIdentifier == "com.apple.dt.xctest.tool", "The tests run in a host app"))
        @MainActor
        func missingSharedApplicationReadsUnknown() {
            #expect(DefaultSession.currentApplicationActivity() == .unknown)
        }


        // MARK: - Helpers

        /// Builds a session that reads `state`, or the real application state without one, and starts its
        /// state check on the calling thread, as `SplunkRum.install(with:)` does.
        private static func buildSession(
            named name: String,
            center: NotificationCenter,
            state: ApplicationActivityStub? = nil
        ) -> DefaultSession {
            let session = DefaultSessionTestBuilder.build(
                named: "backgroundLaunch.\(name)",
                notificationCenter: center,
                applicationActivity: { state?.read() ?? DefaultSession.currentApplicationActivity() }
            )
            session.testSessionTimeout = 60
            DefaultSessionTestBuilder.activateDiscardingCreation(session)

            return session
        }
    }

#endif
