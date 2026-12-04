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

import XCTest

@testable import SplunkAgent

final class API10SessionTests: XCTestCase {

    // MARK: - API Tests

    func testSession() throws {
        // Touch `Session` property
        let agent = try AgentTestBuilder.buildDefault()
        let session = agent.session
        XCTAssertNotNil(session)

        // State properties (READ)
        let currentSessionId = session.state.id
        XCTAssertNotNil(currentSessionId)

        let currentSamplingRate = session.state.samplingRate
        XCTAssertNotNil(currentSamplingRate)

        // Methods
        let sessionId = session.sessionId(for: Date())
        XCTAssertNotNil(sessionId)
    }

    func testSessionIdForNonfiniteDateIsNil() throws {
        let agent = try AgentTestBuilder.buildDefault()

        XCTAssertNil(agent.session.sessionId(for: Date(timeIntervalSince1970: .infinity)))
        XCTAssertNil(agent.session.sessionId(for: Date(timeIntervalSince1970: .nan)))
    }

    func testNoSessionStatePreservesLegacyAPI() throws {
        let sessionManager = DefaultSession(
            notificationCenter: NotificationCenter(),
            applicationActivity: { .inactive },
            scheduleDeadline: { _, _ in nil }
        )
        let agent = try AgentTestBuilder.build(
            with: ConfigurationTestBuilder.buildDefault(),
            session: sessionManager
        )

        XCTAssertNil(agent.session.state.id)
        XCTAssertNil(agent.session.state.start)
        XCTAssertNil(agent.session.state.lastActivity)
        XCTAssertNil(agent.session.metadata)
        XCTAssertNil(sessionManager.currentSessionId)
    }

    func testStateIdIsPresentWhenSessionExists() throws {
        let agent = try AgentTestBuilder.buildDefault()

        XCTAssertFalse(try XCTUnwrap(agent.session.state.id).isEmpty)
        XCTAssertNotNil(agent.session.state.start)
        XCTAssertNotNil(agent.session.state.lastActivity)
    }

    func testStateIdUpdatesAfterRotation() throws {
        let defaultSession = try DefaultSessionTestBuilder.build(named: "stateIdRotationTest")
        let agent = try AgentTestBuilder.build(
            with: ConfigurationTestBuilder.buildDefault(),
            session: defaultSession
        )
        let originalId = try XCTUnwrap(agent.session.state.id)

        defaultSession.rotateSession()

        let rotatedId = try XCTUnwrap(agent.session.state.id)
        XCTAssertNotEqual(rotatedId, originalId)
    }

    func testStateIdTracksSessionCreationAndEnd() throws {
        let sessionManager = DefaultSession(
            notificationCenter: NotificationCenter(),
            applicationActivity: { .inactive },
            scheduleDeadline: { _, _ in nil }
        )
        let agent = try AgentTestBuilder.build(
            with: ConfigurationTestBuilder.buildDefault(),
            session: sessionManager
        )

        XCTAssertNil(agent.session.state.id)

        sessionManager.applicationDidBecomeActive()
        let foregroundSessionId = try XCTUnwrap(agent.session.state.id)
        XCTAssertFalse(foregroundSessionId.isEmpty)

        sessionManager.endSession()
        XCTAssertNil(agent.session.state.id)
    }

    func testMetadataIsValidBase64JSON() throws {
        let agent = try AgentTestBuilder.buildDefault()
        let metadataString = try XCTUnwrap(agent.session.metadata)

        // Must be valid Base64
        let jsonData = try XCTUnwrap(Data(base64Encoded: metadataString))

        // Must decode into a valid SessionMetadata
        let metadata = try JSONDecoder().decode(SessionMetadata.self, from: jsonData)

        XCTAssertEqual(metadata.sessionId, agent.session.state.id)
        XCTAssertGreaterThan(metadata.sessionStart, 0)
        XCTAssertGreaterThanOrEqual(metadata.sessionLastActivity, metadata.sessionStart)
    }

    func testMetadataAnonymousUserIdPresentWhenTrackingEnabled() throws {
        let agent = try AgentTestBuilder.buildDefault()
        agent.user.preferences.trackingMode = .anonymousTracking

        let metadataString = try XCTUnwrap(agent.session.metadata)
        let jsonData = try XCTUnwrap(Data(base64Encoded: metadataString))
        let metadata = try JSONDecoder().decode(SessionMetadata.self, from: jsonData)

        XCTAssertNotNil(metadata.anonymousUserId)
    }

    func testMetadataAnonymousUserIdAbsentWhenTrackingDisabled() throws {
        let agent = try AgentTestBuilder.buildDefault()
        agent.user.preferences.trackingMode = .noTracking

        let metadataString = try XCTUnwrap(agent.session.metadata)
        let jsonData = try XCTUnwrap(Data(base64Encoded: metadataString))
        let metadata = try JSONDecoder().decode(SessionMetadata.self, from: jsonData)

        XCTAssertNil(metadata.anonymousUserId)
    }

    func testMetadataSessionIdUpdatesAfterRotation() throws {
        let testName = "metadataSessionRotationTest"
        let defaultSession = try DefaultSessionTestBuilder.build(named: testName)
        let agent = try AgentTestBuilder.buildDefault()
        agent.currentSession = defaultSession
        defaultSession.owner = agent

        let metadataBefore = try XCTUnwrap(agent.session.metadata)
        let jsonBefore = try XCTUnwrap(Data(base64Encoded: metadataBefore))
        let before = try JSONDecoder().decode(SessionMetadata.self, from: jsonBefore)

        defaultSession.rotateSession()

        let metadataAfter = try XCTUnwrap(agent.session.metadata)
        let jsonAfter = try XCTUnwrap(Data(base64Encoded: metadataAfter))
        let after = try JSONDecoder().decode(SessionMetadata.self, from: jsonAfter)

        XCTAssertNotEqual(before.sessionId, after.sessionId)
    }

    func testMetadataIsBuiltFromOneSnapshot() throws {
        let snapshot = SessionSnapshot(
            session: SessionItem(id: "snapshot-session", start: Date(timeIntervalSince1970: 1_000)),
            lastActivity: Date(timeIntervalSince1970: 2_000)
        )
        let agent = try AgentTestBuilder.build(
            with: ConfigurationTestBuilder.buildDefault(),
            session: SnapshotOnlySession(snapshot: snapshot)
        )

        let metadataString = try XCTUnwrap(agent.session.metadata)
        let jsonData = try XCTUnwrap(Data(base64Encoded: metadataString))
        let metadata = try JSONDecoder().decode(SessionMetadata.self, from: jsonData)

        XCTAssertEqual(metadata.sessionId, "snapshot-session")
        XCTAssertEqual(metadata.sessionStart, 1_000_000)
        XCTAssertEqual(metadata.sessionLastActivity, 2_000_000)
    }


    // MARK: - No-session public surface

    func testNonOperationalSessionReportsNoSession() {
        let session = NoOpSession()

        XCTAssertNil(session.currentSessionId)
        XCTAssertNil(session.currentSessionItem)
        XCTAssertNil(session.currentSessionStart)
        XCTAssertNil(session.currentSessionLastActivity)
        XCTAssertNil(session.currentSessionSnapshot)
        XCTAssertNil(session.sessionId(for: Date()))
        XCTAssertNil(session.sessionId(for: Date().addingTimeInterval(-3_600)))
    }

    func testStateAccessorsReportNoSessionAsNil() throws {
        let agent = try AgentTestBuilder.build(
            with: ConfigurationTestBuilder.buildDefault(),
            session: NoOpSession()
        )

        XCTAssertNil(agent.session.state.id)
        XCTAssertNil(agent.session.state.start)
        XCTAssertNil(agent.session.state.lastActivity)
        XCTAssertNil(agent.session.metadata)
    }
}


/// A session whose separate getters disagree with its snapshot, so a test can tell which one a
/// reader used.
private struct SnapshotOnlySession: AgentSession {
    let snapshot: SessionSnapshot

    let currentSessionId: String? = "separate-session"
    let currentSessionStart: Date? = Date(timeIntervalSince1970: 3_000)
    let currentSessionLastActivity: Date? = Date(timeIntervalSince1970: 4_000)
    let didReadStoredSessions = true

    var currentSessionItem: SessionItem? {
        SessionItem(id: "separate-session", start: Date(timeIntervalSince1970: 3_000))
    }

    var currentSessionSnapshot: SessionSnapshot? {
        snapshot
    }

    func sessionId(for _: Date) -> String? {
        nil
    }

    func trackActivity(at _: Date) {}

    func trackAcceptedTelemetry(forSessionId _: String) {}
}
