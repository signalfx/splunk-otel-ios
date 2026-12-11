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

import CiscoSessionReplay
import Foundation
import SplunkSessionReplayProxy
import XCTest

@testable import SplunkAgent
@testable import SplunkOpenTelemetry

/// Session Replay chunks, the sessions that cover them, and whether the module keeps them.
///
/// The tests use a real `DefaultSession` over stored sessions, so the agent's own lookup decides which session
/// covers a chunk's start.
final class EventsReplayChunkTests: XCTestCase {

    // MARK: - Types

    /// An agent wired to a Session Replay stand-in through its real publish path.
    private struct Fixture {
        /// Holds the agent for the test, as the event manager keeps only an unowned reference to it.
        let agent: SplunkRum
        let session: DefaultSession
        let module: ReplayChunkTestModule
        let eventManager: DefaultEventManager
    }


    // MARK: - Constants

    private static let storageName = "eventsReplayChunkTests"
    private static let earlierSessionId = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"


    // MARK: - No covering session

    func testReplayChunkInGapBetweenSessionsIsKept() throws {
        let maxSessionLength = ConfigurationDefaults.maxSessionLength
        let earlierStart = Date().addingTimeInterval(-3 * maxSessionLength)
        let fixture = try makeFixture(storedSessions: [Self.earlierSession(startingAt: earlierStart)])

        // The chunk starts after the earlier session's length limit, and before the current session
        let metadata = Self.makeMetadata(startingAt: earlierStart.addingTimeInterval(2 * maxSessionLength))
        XCTAssertNil(fixture.session.sessionId(for: metadata.timestamp), "Precondition: no session covers the chunk.")

        fixture.module.publish(metadata: metadata, data: Data([0x01]))

        XCTAssertEqual(fixture.module.deletedMetadata, [], "The agent asked the module to delete a chunk that no session covers.")
        XCTAssertNil(fixture.eventManager.sessionReplayProcessor.storedLastProcessedEvent)
    }

    /// A chunk that starts before every stored session, as one whose session was purged from storage.
    func testReplayChunkOlderThanStoredSessionsIsKept() throws {
        let earlierStart = Date().addingTimeInterval(-60)
        let fixture = try makeFixture(storedSessions: [Self.earlierSession(startingAt: earlierStart)])

        let metadata = Self.makeMetadata(startingAt: earlierStart.addingTimeInterval(-60))
        XCTAssertNil(fixture.session.sessionId(for: metadata.timestamp), "Precondition: no session covers the chunk.")

        fixture.module.publish(metadata: metadata, data: Data([0x01]))

        XCTAssertEqual(fixture.module.deletedMetadata, [], "The agent asked the module to delete a chunk that no session covers.")
        XCTAssertNil(fixture.eventManager.sessionReplayProcessor.storedLastProcessedEvent)
    }

    /// A session that starts in the next millisecond does not cover the chunk, however close its start is.
    func testReplayChunkStartingMillisecondBeforeSessionIsKept() throws {
        let startMs = Int((Date().timeIntervalSince1970 - 60) * 1_000)
        let sessionStart = Date(timeIntervalSince1970: Double(startMs + 1) / 1_000)
        let fixture = try makeFixture(storedSessions: [Self.earlierSession(startingAt: sessionStart)])
        let metadata = CiscoSessionReplay.Metadata(startUnixMs: startMs, endUnixMs: startMs + 1)

        fixture.module.publish(metadata: metadata, data: Data([0x01]))

        XCTAssertEqual(fixture.module.deletedMetadata, [], "The agent asked the module to delete a chunk that no session covers.")
        XCTAssertNil(fixture.eventManager.sessionReplayProcessor.storedLastProcessedEvent)
    }

    /// A chunk start at either end of the integer range matches no session, and the lookup does not trap.
    func testReplayChunkWithOutOfRangeStartIsKept() throws {
        let fixture = try makeFixture(storedSessions: [Self.earlierSession(startingAt: Date().addingTimeInterval(-60))])
        let chunks = [
            CiscoSessionReplay.Metadata(startUnixMs: .max, endUnixMs: .max),
            CiscoSessionReplay.Metadata(startUnixMs: .min, endUnixMs: .min)
        ]

        for metadata in chunks {
            fixture.module.publish(metadata: metadata, data: Data([0x01]))
        }

        XCTAssertEqual(fixture.module.deletedMetadata, [], "The agent asked the module to delete a chunk that no session covers.")
        XCTAssertNil(fixture.eventManager.sessionReplayProcessor.storedLastProcessedEvent)
    }

    func testReplayChunkWithoutSessionDropsItsUserActivity() throws {
        let earlierStart = Date().addingTimeInterval(-60)
        let fixture = try makeFixture(storedSessions: [Self.earlierSession(startingAt: earlierStart)])

        let metadata = Self.makeMetadata(startingAt: earlierStart.addingTimeInterval(-60), length: 10)
        let laterActivityMs = metadata.endUnixMs + 100

        let collector = fixture.eventManager.userActivityCollector
        collector.setRecording(true)
        collector.record(at: Date(timeIntervalSince1970: Double(metadata.startUnixMs + 5) / 1_000))
        collector.record(at: Date(timeIntervalSince1970: Double(metadata.endUnixMs) / 1_000))
        collector.record(at: Date(timeIntervalSince1970: Double(laterActivityMs) / 1_000))

        XCTAssertEqual(publishAnswer(of: fixture.eventManager, for: metadata), false, "The module does not keep the chunk.")

        // Activity on the chunk's end stays for the next chunk, which starts in the same millisecond
        XCTAssertEqual(collector.flush(startMs: metadata.startUnixMs, endMs: metadata.endUnixMs).timestamps, [metadata.endUnixMs])

        // Activity outside the chunk's range stays for the chunk that covers it
        XCTAssertEqual(collector.flush(startMs: metadata.endUnixMs + 1, endMs: laterActivityMs + 1).timestamps.count, 1)
    }

    /// The module ends a chunk and starts the next one at the same instant, so the two chunks share that millisecond.
    ///
    /// Skipping the first chunk, which the module keeps, leaves the activity in the shared millisecond for the next chunk,
    /// which sends it.
    func testSkippedChunkLeavesSharedBoundaryActivityForNextChunk() throws {
        // Only the next chunk has a session: it starts in the shared millisecond
        let boundaryMs = Int((Date().timeIntervalSince1970 - 60) * 1_000)
        let sessionStart = Date(timeIntervalSince1970: (Double(boundaryMs) + 0.5) / 1_000)
        let fixture = try makeFixture(storedSessions: [Self.earlierSession(startingAt: sessionStart)])
        let skippedChunk = CiscoSessionReplay.Metadata(startUnixMs: boundaryMs - 10_000, endUnixMs: boundaryMs)
        let nextChunk = CiscoSessionReplay.Metadata(startUnixMs: boundaryMs, endUnixMs: boundaryMs + 10_000)

        let collector = fixture.eventManager.userActivityCollector
        collector.setRecording(true)
        collector.record(at: Date(timeIntervalSince1970: Double(boundaryMs - 5_000) / 1_000))
        collector.record(at: Date(timeIntervalSince1970: Double(boundaryMs) / 1_000))

        let nextChunkDeleted = expectation(description: "The agent asks the module to delete the next chunk after sending it.")
        fixture.module.onDelete = { metadata in
            if metadata == nextChunk {
                nextChunkDeleted.fulfill()
            }
        }

        fixture.module.publish(metadata: skippedChunk, data: Data([0x01]))
        fixture.module.publish(metadata: nextChunk, data: Data([0x02]))
        wait(for: [nextChunkDeleted], timeout: 5)

        XCTAssertEqual(fixture.module.deletedMetadata, [nextChunk], "The agent did not keep the skipped chunk.")

        let dataEvent = try XCTUnwrap(fixture.eventManager.sessionReplayProcessor.storedLastProcessedEvent)
        let sentActivity = try SessionReplayUserActivityValidator.userActivity(of: dataEvent)
        XCTAssertEqual(sentActivity, [boundaryMs])

        // The activity inside the skipped chunk was dropped, though the module keeps the chunk
        XCTAssertEqual(collector.flush(startMs: skippedChunk.startUnixMs, endMs: nextChunk.endUnixMs).timestamps, [])
    }

    /// A launch that cannot read the stored sessions does not write over them, so the next launch sends the chunk.
    ///
    /// Launch A cannot read the stored sessions, as before the first unlock after a restart, so it keeps the chunk
    /// and writes nothing over the stored sessions. Launch B reads the earlier session and sends the chunk under it.
    func testReplayChunkOfUnreadLaunchIsSentAtNextLaunch() throws {
        let earlierStart = Date().addingTimeInterval(-60)
        let storage = try UserDefaultsStorageTestBuilder.buildCleanStorage(
            named: Self.storageName,
            storing: [Self.earlierSession(startingAt: earlierStart)]
        )
        let metadata = Self.makeMetadata(startingAt: earlierStart.addingTimeInterval(30))

        // Launch A: the stored sessions cannot be read, and protected data is not available
        let launchA = try makeFixture(storage: UnreadableKeyValueStorage(wrapping: storage)) { .unavailable }
        XCTAssertFalse(launchA.session.sessionsModel.didReadStoredSessions, "Precondition: launch A read nothing.")
        XCTAssertEqual(publishAnswer(of: launchA.eventManager, for: metadata), false)

        // Launch B: reads the earlier session, which launch A did not write over
        let launchB = try makeFixture(storage: storage)
        XCTAssertEqual(
            launchB.session.sessionId(for: metadata.timestamp),
            Self.earlierSessionId,
            "Precondition: launch B finds the earlier session."
        )

        let deleted = expectation(description: "The agent asks the module to delete the chunk after sending it.")
        launchB.module.onDelete = { _ in deleted.fulfill() }

        launchB.module.publish(metadata: metadata, data: Data([0x01]))
        wait(for: [deleted], timeout: 5)

        let dataEvent = try XCTUnwrap(launchB.eventManager.sessionReplayProcessor.storedLastProcessedEvent as? SessionReplayDataEvent)
        XCTAssertEqual(dataEvent.sessionId, Self.earlierSessionId)
    }


    // MARK: - Covering session

    /// The chunk's start is cut to whole milliseconds, so it can fall just before a session that started in the same millisecond.
    func testReplayChunkStartingInSessionStartMillisecondIsSentUnderThatSession() throws {
        // A session that starts 0.6 ms into a millisecond, and a chunk whose start is cut to that millisecond
        let startMs = Int((Date().timeIntervalSince1970 - 60) * 1_000)
        let sessionStart = Date(timeIntervalSince1970: (Double(startMs) + 0.6) / 1_000)
        let fixture = try makeFixture(storedSessions: [Self.earlierSession(startingAt: sessionStart)])
        let metadata = CiscoSessionReplay.Metadata(startUnixMs: startMs, endUnixMs: startMs + 1)
        XCTAssertLessThan(metadata.timestamp, sessionStart, "Precondition: the cut chunk start is before the session start.")

        let deleted = expectation(description: "The agent asks the module to delete the chunk after sending it.")
        fixture.module.onDelete = { _ in deleted.fulfill() }

        fixture.module.publish(metadata: metadata, data: Data([0x01]))
        wait(for: [deleted], timeout: 5)

        let dataEvent = try XCTUnwrap(fixture.eventManager.sessionReplayProcessor.storedLastProcessedEvent as? SessionReplayDataEvent)
        XCTAssertEqual(dataEvent.sessionId, Self.earlierSessionId)
    }

    /// A session whose window ends inside the chunk's millisecond can still cover the chunk's real start.
    ///
    /// The earlier session's window ends 0.6 ms into the millisecond that the chunk's cut-down start names.
    func testReplayChunkInSessionsLastMillisecondIsSentUnderThatSession() throws {
        let startMs = Int((Date().timeIntervalSince1970 - 60) * 1_000)
        let fixture = try makeSessionWindowFixture(endingAt: (Double(startMs) + 0.6) / 1_000)
        let metadata = CiscoSessionReplay.Metadata(startUnixMs: startMs, endUnixMs: startMs + 1)

        let deleted = expectation(description: "The agent asks the module to delete the chunk.")
        fixture.module.onDelete = { _ in deleted.fulfill() }

        fixture.module.publish(metadata: metadata, data: Data([0x01]))
        wait(for: [deleted], timeout: 5)

        let dataEvent = try XCTUnwrap(fixture.eventManager.sessionReplayProcessor.storedLastProcessedEvent as? SessionReplayDataEvent)
        XCTAssertEqual(dataEvent.sessionId, Self.earlierSessionId)
    }

    func testReplayChunkCanBelongToSessionEntirelyInsideItsMillisecond() throws {
        let startMs = Int((Date().timeIntervalSince1970 - 60) * 1_000)
        let start = Date(timeIntervalSince1970: Double(startMs) / 1_000)
        let interior = SessionItem(id: Self.earlierSessionId, start: start + 0.0002, closed: true, end: start + 0.0008)
        let next = SessionItem(id: "next", start: Date(timeIntervalSince1970: Double(startMs + 1) / 1_000), closed: true)
        let fixture = try makeFixture(storedSessions: [next, interior])
        let metadata = CiscoSessionReplay.Metadata(startUnixMs: startMs, endUnixMs: startMs + 1)
        let sent = expectation(description: "The agent sends the chunk under the interior session")
        fixture.module.onDelete = { _ in sent.fulfill() }

        fixture.module.publish(metadata: metadata, data: Data([0x01]))
        wait(for: [sent], timeout: 5)

        let event = try XCTUnwrap(fixture.eventManager.sessionReplayProcessor.storedLastProcessedEvent as? SessionReplayDataEvent)
        XCTAssertEqual(event.sessionId, Self.earlierSessionId)
    }

    /// A session whose window ends before the chunk's millisecond does not cover the chunk.
    func testReplayChunkAfterSessionsLastMillisecondIsKept() throws {
        let startMs = Int((Date().timeIntervalSince1970 - 60) * 1_000)
        let fixture = try makeSessionWindowFixture(endingAt: (Double(startMs) - 0.4) / 1_000)
        let metadata = CiscoSessionReplay.Metadata(startUnixMs: startMs, endUnixMs: startMs + 1)

        fixture.module.publish(metadata: metadata, data: Data([0x01]))

        XCTAssertEqual(fixture.module.deletedMetadata, [], "The agent asked the module to delete a chunk that no session covers.")
        XCTAssertNil(fixture.eventManager.sessionReplayProcessor.storedLastProcessedEvent)
    }

    func testReplayChunkUnderCoveringSessionIsSentThenDeleted() throws {
        let earlierStart = Date().addingTimeInterval(-60)
        let fixture = try makeFixture(storedSessions: [Self.earlierSession(startingAt: earlierStart)])

        let metadata = Self.makeMetadata(startingAt: earlierStart.addingTimeInterval(30))
        XCTAssertEqual(
            fixture.session.sessionId(for: metadata.timestamp),
            Self.earlierSessionId,
            "Precondition: the earlier session covers the chunk."
        )

        let deleted = expectation(description: "The agent asks the module to delete the chunk.")
        fixture.module.onDelete = { _ in deleted.fulfill() }

        fixture.module.publish(metadata: metadata, data: Data([0x01]))
        wait(for: [deleted], timeout: 5)

        let dataEvent = try XCTUnwrap(fixture.eventManager.sessionReplayProcessor.storedLastProcessedEvent as? SessionReplayDataEvent)
        XCTAssertEqual(dataEvent.sessionId, Self.earlierSessionId)
        XCTAssertEqual(fixture.module.deletedMetadata, [metadata])
    }

    /// The module keeps a covered chunk that could not be handed to its processor, and offers it again later.
    func testReplayChunkWithCoveringSessionIsKeptWhenNotHandedOver() throws {
        let earlierStart = Date().addingTimeInterval(-60)
        let fixture = try makeFixture(storedSessions: [Self.earlierSession(startingAt: earlierStart)])
        fixture.eventManager.sessionReplayIndexer = MockEventIndexer(isReady: false)

        let metadata = Self.makeMetadata(startingAt: earlierStart.addingTimeInterval(30))
        XCTAssertNotNil(fixture.session.sessionId(for: metadata.timestamp), "Precondition: a session covers the chunk.")

        XCTAssertEqual(publishAnswer(of: fixture.eventManager, for: metadata), false)
        XCTAssertNil(fixture.eventManager.sessionReplayProcessor.storedLastProcessedEvent)
    }


    // MARK: - Helpers

    /// Builds an agent whose session reads the given stored sessions, or finds nothing stored when `nil`.
    ///
    /// At creation the session closes the newest stored session and starts the current one, as at an app launch.
    private func makeFixture(storedSessions: [SessionItem]?) throws -> Fixture {
        guard let storedSessions else {
            return try makeFixture(storage: UserDefaultsStorageTestBuilder.buildCleanStorage(named: Self.storageName))
        }

        return try makeFixture(storage: UserDefaultsStorageTestBuilder.buildCleanStorage(named: Self.storageName, storing: storedSessions))
    }

    /// Builds an agent, as at an app launch, whose session reads and writes its sessions in the given storage.
    ///
    /// The session list hears no availability notifications; `protectedDataState` says whether protected data
    /// is available.
    private func makeFixture(
        storage: KeyValueStorage,
        protectedDataState: @escaping () -> ProtectedDataState = { .available }
    ) throws -> Fixture {
        // Building the event manager registers its tracer provider globally
        restoreOpenTelemetryGlobalsAtTeardown()

        let sessionsModel = SessionsModel(storage: storage, notificationCenter: NotificationCenter(), protectedDataState: protectedDataState)

        // As at a launch with the default `allowBackgroundSessionCreation` (`true`): activation creates the session
        let session = DefaultSession(
            sessionsModel: sessionsModel,
            allowBackgroundSessionCreation: true,
            applicationActivity: { .active },
            scheduleDeadline: { _, _ in nil }
        )
        let configuration = try ConfigurationTestBuilder.buildDefault()
        let agent = try AgentTestBuilder.build(with: configuration, session: session)
        stopAtTeardown(agent)

        let modulesManager = DefaultModulesManager(
            rawConfiguration: nil,
            moduleConfigurations: nil,
            for: ReplayChunkTestModulesPool.self
        )
        agent.modulesManager = modulesManager

        let eventManager = try DefaultEventManager(with: configuration, agent: agent)
        agent.eventManager = eventManager
        agent.registerModulePublish()

        // In-memory stand-ins for the persistent index and the recording-event memory
        eventManager.sessionReplayIndexer = MockEventIndexer(isReady: true)
        eventManager.sessionReplayMemorizer = MockEventMemorizer()

        let module = try XCTUnwrap(modulesManager.module(ofType: ReplayChunkTestModule.self))

        return Fixture(agent: agent, session: session, module: module, eventManager: eventManager)
    }

    /// An earlier session, two minutes old, whose stored end bounds its window at the given time since 1970.
    private func makeSessionWindowFixture(endingAt windowEnd: TimeInterval) throws -> Fixture {
        let sessionStart = Date().addingTimeInterval(-120)
        let earlier = SessionItem(id: Self.earlierSessionId, start: sessionStart, closed: true, end: Date(timeIntervalSince1970: windowEnd))

        return try makeFixture(storedSessions: [earlier])
    }

    /// Publishes a chunk straight to the event manager and returns its answer to the module.
    private func publishAnswer(of eventManager: DefaultEventManager, for metadata: CiscoSessionReplay.Metadata) -> Bool? {
        let answered = expectation(description: "The agent answers the publish.")
        var answer: Bool?

        eventManager.publish(data: Data([0x01]), metadata: metadata) { result in
            answer = result
            answered.fulfill()
        }
        wait(for: [answered], timeout: 5)

        return answer
    }

    private static func earlierSession(startingAt start: Date) -> SessionItem {
        SessionItem(id: earlierSessionId, start: start, closed: true)
    }

    private static func makeMetadata(startingAt start: Date, length: Int = 1) -> CiscoSessionReplay.Metadata {
        let startUnixMs = Int(start.timeIntervalSince1970 * 1_000)

        return CiscoSessionReplay.Metadata(startUnixMs: startUnixMs, endUnixMs: startUnixMs + length)
    }
}
