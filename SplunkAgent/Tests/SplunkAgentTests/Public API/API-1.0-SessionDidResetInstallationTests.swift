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

import XCTest

@testable import SplunkAgent

/// The first session's did-reset after an installation.
///
/// `SplunkRum.install` creates the session while it initializes the agent, before it sets
/// `SplunkRum.shared`. The session's did-reset notification is held until that is done.
final class SessionDidResetInstallationTests: XCTestCase {

    // MARK: - Private

    /// What an observer saw in a did-reset notification.
    private struct Observation {
        let sessionId: String?
        let sharedSessionId: String?
        let installReturned: Bool
        let isMainThread: Bool
    }

    private let lock = NSLock()
    private var observations: [Observation] = []
    private var installReturned = false


    // MARK: - Tests lifecycle

    override func setUp() {
        super.setUp()

        observations = []
        installReturned = false
        resetSharedAgentForTest()
    }

    override func tearDown() {
        SplunkRum.resetSharedInstance()

        super.tearDown()
    }


    // MARK: - Tests

    /// On the main thread, the first did-reset is posted before `install` returns, after it has set `SplunkRum.shared`.
    func testFirstDidResetAfterMainInstallReadsInstalledAgent() throws {
        let observer = observeDidReset()
        defer { NotificationCenter.default.removeObserver(observer) }

        let agent = try SplunkRum.install(with: ConfigurationTestBuilder.buildDefault())
        lock.withLock { installReturned = true }

        let sessionId = try XCTUnwrap(agent.session.state.id)
        let ownObservations = observations(of: sessionId)
        let observation = try XCTUnwrap(ownObservations.first, "The first did-reset was not posted.")

        XCTAssertEqual(ownObservations.count, 1)
        XCTAssertFalse(observation.installReturned, "On the main thread, it is posted before install returns.")
        XCTAssertEqual(observation.sharedSessionId, sessionId, "SplunkRum.shared is the installed agent.")
        XCTAssertTrue(observation.isMainThread)
    }

    /// Off the main thread, the first did-reset is posted later on the main queue.
    func testFirstDidResetAfterOffMainInstallIsOnMainThread() throws {
        let observer = observeDidReset()
        defer { NotificationCenter.default.removeObserver(observer) }

        let configuration = try ConfigurationTestBuilder.buildDefault()
        let installed = expectation(description: "Install returned")
        var installResult: Result<SplunkRum, Error>?

        // The main thread keeps running while the agent installs, so an install step that needs it cannot hang
        DispatchQueue.global()
            .async {
                installResult = Result { try SplunkRum.install(with: configuration) }
                installed.fulfill()
            }
        wait(for: [installed], timeout: 30)

        // The first did-reset was queued on the main queue before install returned
        drainMainQueue()

        let agent = try XCTUnwrap(installResult).get()
        let sessionId = try XCTUnwrap(agent.session.state.id)
        let ownObservations = observations(of: sessionId)
        let observation = try XCTUnwrap(ownObservations.first, "The first did-reset was not posted.")

        XCTAssertEqual(ownObservations.count, 1)
        XCTAssertTrue(observation.isMainThread, "Session notifications are posted on the main thread.")
        XCTAssertEqual(observation.sharedSessionId, sessionId, "SplunkRum.shared is the installed agent.")
    }

    /// A second `install` returns the installed agent and announces nothing.
    func testRepeatedInstallPostsNothing() throws {
        let observer = observeDidReset()
        defer { NotificationCenter.default.removeObserver(observer) }

        let configuration = try ConfigurationTestBuilder.buildDefault()
        let agent = try SplunkRum.install(with: configuration)
        let sameAgent = try SplunkRum.install(with: configuration)

        XCTAssertTrue(agent === sameAgent)
        XCTAssertEqual(try observations(of: XCTUnwrap(agent.session.state.id)).count, 1)
    }


    // MARK: - Private methods

    private func observeDidReset() -> NSObjectProtocol {
        NotificationCenter.default.addObserver(
            forName: Session.sessionDidResetNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            self?.record(notification)
        }
    }

    private func record(_ notification: Notification) {
        let sharedSessionId = SplunkRum.shared.session.state.id

        lock.withLock {
            observations.append(
                Observation(
                    sessionId: notification.object as? String,
                    sharedSessionId: sharedSessionId,
                    installReturned: installReturned,
                    isMainThread: Thread.isMainThread
                )
            )
        }
    }

    /// The observations of the given session's did-reset; agents of other tests post on the same center.
    private func observations(of sessionId: String) -> [Observation] {
        lock.withLock { observations }
            .filter { $0.sessionId == sessionId }
    }
}


#if os(iOS) || os(tvOS) || os(visionOS)

    extension SessionDidResetInstallationTests {

        // MARK: - Lifecycle during installation

        /// A lifecycle change cannot rotate the session while the agent is built.
        ///
        /// `install` builds the agent with `SplunkRum(with:)` and sets `SplunkRum.shared` after it. A foreground
        /// entry on the main thread in between would rotate the session and post its held first did-reset early.
        func testAgentInitializationDoesNotRotateOnLifecycle() throws {
            let recorder = SessionResetRecorder()
            let agent = try SplunkRum(with: ConfigurationTestBuilder.buildDefault())
            stopAtTeardown(agent)

            let session = try XCTUnwrap(agent.currentSession as? DefaultSession)
            let initialId = try XCTUnwrap(session.currentSessionId)

            // The session has been in the background for longer than its timeout
            session.testSessionTimeout = 0
            session.enterBackground = Date().addingTimeInterval(-1)
            NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)

            XCTAssertEqual(session.currentSessionId, initialId, "The session does not rotate before install sets the agent.")
            XCTAssertEqual(recorder.posts(naming: [initialId]), [])
        }

        /// After `install`, a lifecycle change rotates the session, after the first did-reset.
        ///
        /// The rotation's did-reset observer reads the installed agent's new session.
        func testRotationAfterInstallFollowsFirstDidReset() throws {
            let observer = observeDidReset()
            defer { NotificationCenter.default.removeObserver(observer) }
            let recorder = SessionResetRecorder()

            let agent = try SplunkRum.install(with: ConfigurationTestBuilder.buildDefault())
            lock.withLock { installReturned = true }

            let session = try XCTUnwrap(agent.currentSession as? DefaultSession)
            let initialId = try XCTUnwrap(session.currentSessionId)

            // The session has been in the background for longer than its timeout
            session.testSessionTimeout = 0
            session.enterBackground = Date().addingTimeInterval(-1)
            NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
            session.testSessionTimeout = nil

            let newId = try XCTUnwrap(session.currentSessionId)
            XCTAssertNotEqual(newId, initialId, "Install starts refreshing the session.")
            XCTAssertEqual(
                recorder.posts(naming: [initialId, newId]),
                [.didReset(initialId), .willReset(initialId), .didReset(newId)]
            )

            let rotation = try XCTUnwrap(observations(of: newId).first, "The rotation's did-reset was not posted.")
            XCTAssertTrue(rotation.installReturned)
            XCTAssertEqual(rotation.sharedSessionId, newId, "SplunkRum.shared is the installed agent.")
        }
    }

#endif
