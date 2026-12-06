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

import SplunkCommon
import XCTest

@testable import SplunkAgent

final class DefaultSessionTests: XCTestCase {

    // MARK: - Basic logic

    func testBusinessLogic() throws {
        let testName = "defaultSessionTest"
        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: testName)
        let sessionModel = SessionsModel(storage: storage)
        let agent = try AgentTestBuilder.buildDefault()

        // After the object is created, there should be one open session
        let defaultSession = DefaultSession(sessionsModel: sessionModel)
        defaultSession.owner = agent
        XCTAssertEqual(sessionModel.sessions.count, 1)

        var resumedSessionItem = sessionModel.sessions[0]
        XCTAssertEqual(resumedSessionItem.id, defaultSession.currentSessionId)
        XCTAssertNil(resumedSessionItem.closed)

        // Check session id length
        XCTAssertTrue(resumedSessionItem.id.count == 32)

        // Check session id format
        try HexIDValidator.checkFormat(resumedSessionItem.id)

        /* Rotate Session */
        defaultSession.rotateSession()

        // After rotation we should have two sessions with the correct settings
        resumedSessionItem = sessionModel.sessions[0]
        let currentSessionItem = sessionModel.sessions[1]
        XCTAssertNotEqual(resumedSessionItem.id, currentSessionItem.id)


        /* End and Close Session */
        defaultSession.endSession()

        // Ended session should be closed
        let currentSession = defaultSession.currentSession
        let currentsessionClosed = try XCTUnwrap(currentSession.closed)
        XCTAssertTrue(currentsessionClosed)

        // State after ending should be saved in storage
        let keysPrefix = "\(PackageIdentifier.default).\(testName)."
        let matchedSessions = PersistentSessionsValidator.findPersistentMatches(
            with: sessionModel.sessions,
            keysPrefix: keysPrefix,
            storageKey: UserDefaultsStorageTestBuilder.defaultKey
        )
        XCTAssertEqual(sessionModel.sessions, matchedSessions)
    }

    func testSessionForLogic() throws {
        let maxSessionLength = 5.0
        let sessionTimeout = 1.0

        let configuration = try ConfigurationTestBuilder.buildDefault()

        // After the object is created, there should be one open session
        let testName = "sessionForLogicTest"
        let defaultSession = try DefaultSessionTestBuilder.build(named: testName)
        defaultSession.testMaxSessionLength = maxSessionLength
        defaultSession.testSessionTimeout = sessionTimeout

        // We need to create a full agent as our session runner for this test
        let agent = try AgentTestBuilder.build(with: configuration, session: defaultSession)

        // Re-link session and agent each other
        defaultSession.owner = agent
        agent.currentSession = defaultSession

        let resumedSessionItem = defaultSession.currentSessionItem
        let resumedSessionId = resumedSessionItem.id

        var lastSessionItem = resumedSessionItem
        var lastSessionId = lastSessionItem.id

        // Retrieved session ID should be the resumed ID
        var retrievedSessionId = defaultSession.sessionId(for: Date())
        XCTAssertEqual(retrievedSessionId, resumedSessionId)

        // The refresh timer runs on this thread and rotates the session some time after the maximum session
        // length. Wait for the rotation itself, as a fixed wait fails when this thread stalls for a few
        // seconds during the rotation (while it writes the sessions, for instance).
        let hasRotated = waitOnMainThread {
            defaultSession.currentSessionId != resumedSessionId
        }
        XCTAssertTrue(hasRotated, "The session was not rotated.")

        // The second session is the last one this test looks at, so no third session may follow it
        defaultSession.refreshJob?.suspend()

        // After exceeding the maximum session length, we should get a new ID
        lastSessionItem = defaultSession.currentSessionItem
        lastSessionId = lastSessionItem.id

        XCTAssertNotEqual(lastSessionId, resumedSessionId)
        XCTAssertEqual(defaultSession.sessionId(for: lastSessionItem.start + 0.5), lastSessionId)

        // If we have no session in that period we should get `nil`
        let oneWeekInterval: TimeInterval = 7 * 24 * 60 * 60
        let weekAgo = Date() - oneWeekInterval

        retrievedSessionId = defaultSession.sessionId(for: weekAgo)
        XCTAssertNil(retrievedSessionId)

        let threshold: TimeInterval = 0.001
        var timestamp = Date()

        // Test session right before the first session's start
        timestamp = resumedSessionItem.start - threshold
        retrievedSessionId = defaultSession.sessionId(for: timestamp)
        XCTAssertNil(retrievedSessionId)

        // Test session right after the first session's start
        timestamp = resumedSessionItem.start + threshold
        retrievedSessionId = defaultSession.sessionId(for: timestamp)
        XCTAssertEqual(retrievedSessionId, resumedSessionId)

        // Test session right before the second session's start
        timestamp = lastSessionItem.start - threshold
        retrievedSessionId = defaultSession.sessionId(for: timestamp)
        XCTAssertEqual(retrievedSessionId, resumedSessionId)

        // Test session right after the second session's start
        timestamp = lastSessionItem.start + threshold
        retrievedSessionId = defaultSession.sessionId(for: timestamp)
        XCTAssertEqual(retrievedSessionId, lastSessionId)

        // Test session right before the second session's end
        timestamp = lastSessionItem.start + maxSessionLength - threshold
        retrievedSessionId = defaultSession.sessionId(for: timestamp)
        XCTAssertEqual(retrievedSessionId, lastSessionId)

        // Test session right after the second session's end
        let tolerance = defaultSession.sessionRefreshInterval + DefaultSession.refreshTolerance
        timestamp = lastSessionItem.start + maxSessionLength + tolerance + threshold
        retrievedSessionId = defaultSession.sessionId(for: timestamp)
        XCTAssertNil(retrievedSessionId)
    }

    /// A lookup before refreshing starts allows for the refresh job's tolerance.
    ///
    /// The tolerance is a constant, so the lookup does not depend on the refresh job.
    func testSessionLookupBeforeRefreshingAllowsForTolerance() throws {
        let session = try DefaultSessionTestBuilder.build(named: "lookupBeforeRefreshingTest", startsRefreshing: false)
        let maxSessionLength = 5.0
        session.testMaxSessionLength = maxSessionLength
        let start = session.currentSessionStart
        let limit = maxSessionLength + session.sessionRefreshInterval

        XCTAssertNil(session.refreshJob)
        XCTAssertEqual(session.sessionId(for: start + limit + 0.05), session.currentSessionId)
        XCTAssertNil(session.sessionId(for: start + limit + DefaultSession.refreshTolerance + 0.05))

        session.startRefreshing()
        XCTAssertEqual(session.refreshJob?.tolerance, DefaultSession.refreshTolerance)
    }

    /// A date that is not a finite time, or is far outside any session, belongs to no session.
    func testSessionIdForNonfiniteOrOutOfRangeDateIsNil() throws {
        let defaultSession = try DefaultSessionTestBuilder.build(named: "nonfiniteDateLookupTest")
        let dates = [
            Date(timeIntervalSince1970: .infinity),
            Date(timeIntervalSince1970: -.infinity),
            Date(timeIntervalSince1970: .nan),
            Date(timeIntervalSince1970: 1e16),
            Date(timeIntervalSince1970: -1e16)
        ]

        for date in dates {
            XCTAssertNil(defaultSession.sessionId(for: date), "Seconds since 1970: \(date.timeIntervalSince1970)")
        }
    }

    /// A time in the same millisecond as a session's start, but before it, belongs to the previous session.
    func testSessionIdKeepsFullPrecisionAtSessionStart() throws {
        let startMs = ((Date().timeIntervalSince1970 - 60) * 1_000).rounded(.down)
        let previous = SessionItem(
            id: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            start: Date(timeIntervalSince1970: (startMs - 60_000) / 1_000),
            closed: true
        )
        let next = SessionItem(
            id: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
            start: Date(timeIntervalSince1970: (startMs + 0.6) / 1_000),
            closed: true
        )
        let defaultSession = try DefaultSessionTestBuilder.build(named: "fullPrecisionLookupTest", storedSessions: [previous, next])

        XCTAssertEqual(defaultSession.sessionId(for: Date(timeIntervalSince1970: (startMs + 0.3) / 1_000)), previous.id)
        XCTAssertEqual(defaultSession.sessionId(for: Date(timeIntervalSince1970: (startMs + 0.9) / 1_000)), next.id)
    }

    /// Test whether next application launch creates a new session.
    func testNextLaunchSession() throws {
        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: "nextLaunchSessionTest")
        let sessionModel = SessionsModel(storage: storage)

        let previousSession = DefaultSession(sessionsModel: sessionModel)
        let previousSessionId = previousSession.currentSession.id

        let nextSession = DefaultSession(sessionsModel: sessionModel)
        let nextSessionId = nextSession.currentSession.id

        XCTAssertNotEqual(previousSessionId, nextSessionId)

        XCTAssertTrue(sessionModel.sessions.count == 2)

        let previousSessionUpdated = try XCTUnwrap(sessionModel.sessions.first)
        let closed = try XCTUnwrap(previousSessionUpdated.closed)
        XCTAssertTrue(closed)
    }


    // MARK: - Last activity

    func testLastActivityFallsBackToSessionStart() throws {
        let defaultSession = try DefaultSessionTestBuilder.build(named: "lastActivityFallbackTest")

        // Without any tracked activity, lastActivity should equal sessionStart
        XCTAssertEqual(
            defaultSession.currentSessionLastActivity,
            defaultSession.currentSessionStart
        )
    }

    func testLastActivityUpdatesAfterTracking() throws {
        let defaultSession = try DefaultSessionTestBuilder.build(named: "lastActivityUpdateTest")

        let activityDate = Date().addingTimeInterval(10)
        defaultSession.trackActivity(at: activityDate)

        // Give async barrier write time to complete
        simulateMainThreadWait(duration: 0.1)

        XCTAssertEqual(
            defaultSession.currentSessionLastActivity.timeIntervalSinceReferenceDate,
            activityDate.timeIntervalSinceReferenceDate,
            accuracy: 0.001
        )
    }

    func testLastActivityResetsAfterSessionRotation() throws {
        let defaultSession = try DefaultSessionTestBuilder.build(named: "lastActivityRotationTest")

        defaultSession.trackActivity(at: Date().addingTimeInterval(10))
        simulateMainThreadWait(duration: 0.1)

        defaultSession.rotateSession()

        // After rotation lastActivity should fall back to the new session's start
        XCTAssertEqual(
            defaultSession.currentSessionLastActivity,
            defaultSession.currentSessionStart
        )
    }


    // MARK: - Notifications

    func testEmittedNotification() throws {
        // After the object is created, there should be one open session
        let testName = "emittedNotificationTest"
        let defaultSession = try DefaultSessionTestBuilder.build(named: testName)
        let beforeResetId = defaultSession.currentSessionId


        // Watch for notification emitted *before* reset
        _ = expectation(
            forNotification: DefaultSession.sessionWillResetNotification,
            object: beforeResetId,
            handler: nil
        )

        // Watch for notification emitted *after* reset
        _ = expectation(
            forNotification: DefaultSession.sessionDidResetNotification,
            object: nil,
            handler: nil
        )

        // Rotate current session
        defaultSession.rotateSession()

        // We need to wait for notification delivery
        waitForExpectations(timeout: 3, handler: nil)
    }
}


#if os(iOS) || os(tvOS) || os(visionOS)

    extension DefaultSessionTests {

        // MARK: - Application lifecycle

        func testEnterBackground() async throws {
            let configuration = try ConfigurationTestBuilder.buildDefault()

            // After the object is created, there should be one open session
            let testName = "enterBackgroundTest"
            let defaultSession = try DefaultSessionTestBuilder.build(named: testName)
            defaultSession.testSessionTimeout = 30

            // We need to create a full agent as our session runner for this test
            let agent = try AgentTestBuilder.build(with: configuration, session: defaultSession)

            /* Going into the background for *allowed* time */
            let resumedSessionId = defaultSession.currentSessionId
            try await simulateBackgroundStay(for: defaultSession, duration: 3)
            simulateMainThreadWait(duration: 2)

            // The current session should be the same
            var lastSessionId = defaultSession.currentSessionId
            XCTAssertEqual(lastSessionId, resumedSessionId)

            // Simulate some inactivity
            simulateMainThreadWait(duration: 5)

            // After a previous stay in the background and some inactivity time,
            // there should be the same session ID.
            lastSessionId = defaultSession.currentSessionId
            XCTAssertEqual(lastSessionId, resumedSessionId)


            /* Going into the background for *too long* time */
            try await simulateBackgroundStay(for: defaultSession, duration: 30)

            // The current session should *not* be the same immediately
            XCTAssertNotEqual(lastSessionId, defaultSession.currentSessionId)
            XCTAssertNotNil(agent)
        }

        func testTerminateApplication() throws {
            // After the object is created, there should be one open session
            let testName = "terminateApplicationTest"
            let defaultSession = try DefaultSessionTestBuilder.build(named: testName)


            // Watch for notification emitted from simulated UIKit
            _ = expectation(
                forNotification: UIApplication.willTerminateNotification,
                object: nil,
                handler: nil
            )

            // Send simulated termination
            NotificationCenter.default.post(
                name: UIApplication.willTerminateNotification,
                object: nil
            )

            // We need to wait for notification delivery
            waitForExpectations(timeout: 5, handler: nil)

            // Current session should be closed
            let currentSession = defaultSession.currentSession
            let currentsessionClosed = try XCTUnwrap(currentSession.closed)
            XCTAssertTrue(currentsessionClosed)
        }
    }

#endif
