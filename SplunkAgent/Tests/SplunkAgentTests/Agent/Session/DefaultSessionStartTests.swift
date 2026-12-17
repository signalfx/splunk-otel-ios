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
import OpenTelemetryApi
import OpenTelemetrySdk
import SplunkCommon
import XCTest

@testable import SplunkAgent
@testable import SplunkOpenTelemetry

final class DefaultSessionStartTests: XCTestCase {

    // MARK: - Private

    /// Keeps the sessions' weak owners alive for the tests.
    private var retainedAgents: [SplunkRum] = []

    /// Waiting time for asserting that an event is not sent.
    private let absenceTimeout: TimeInterval = 0.3


    // MARK: - Setup

    override func setUp() {
        super.setUp()

        retainedAgents = []
        restoreOpenTelemetryGlobalsAtTeardown()
    }

    override func tearDown() {
        retainedAgents = []

        super.tearDown()
    }


    // MARK: - Held session start

    func testSessionStartIsHeldUntilAcceptedTelemetry() throws {
        let (defaultSession, eventManager) = try buildSession(named: "heldSessionStartTest")

        // Tracked activity alone does not release the session start
        let notSentForActivity = expectSessionStart(from: eventManager, isInverted: true)
        defaultSession.trackActivity(at: Date())
        wait(for: [notSentForActivity], timeout: absenceTimeout)

        // Accepted telemetry releases it, with the session's own start and no previous session
        let sent = expectSessionStart(from: eventManager)
        try defaultSession.trackAcceptedTelemetry(forSessionId: XCTUnwrap(defaultSession.currentSessionId))
        wait(for: [sent], timeout: 1)

        let event = try XCTUnwrap(eventManager.sentEvents.first)
        XCTAssertEqual(event.sessionId, defaultSession.currentSessionId)
        XCTAssertEqual(event.timestamp, defaultSession.currentSessionStart)
        XCTAssertNil(event.attributes?["session.previous_id"])

        // Further telemetry does not repeat it
        let notRepeated = expectSessionStart(from: eventManager, isInverted: true)
        try defaultSession.trackAcceptedTelemetry(forSessionId: XCTUnwrap(defaultSession.currentSessionId))
        wait(for: [notRepeated], timeout: absenceTimeout)

        XCTAssertEqual(eventManager.sentEvents.count, 1)
    }

    func testSessionStartIgnoresTelemetryOfOtherSession() throws {
        let (defaultSession, eventManager) = try buildSession(named: "otherSessionStartTest")

        let notSent = expectSessionStart(from: eventManager, isInverted: true)
        defaultSession.trackAcceptedTelemetry(forSessionId: "some-other-session")

        wait(for: [notSent], timeout: absenceTimeout)
    }


    // MARK: - Rotation

    func testRotationKeepsStartOfReplacedSessionForLateTelemetry() throws {
        let (defaultSession, eventManager) = try buildSession(named: "rotationKeepTest")
        let replacedSessionId = try XCTUnwrap(defaultSession.currentSessionId)

        let agent = try XCTUnwrap(retainedAgents.last)

        // The new session starts on screen A, and its first telemetry comes from screen B
        agent.runtimeAttributes.updateScreenName("ScreenA")
        defaultSession.rotateSession()
        agent.runtimeAttributes.updateScreenName("ScreenB")

        // The new session sends its own start first, not linked to the replaced session,
        // and with the screen shown when it started
        let sent = expectSessionStart(from: eventManager)
        try defaultSession.trackAcceptedTelemetry(forSessionId: XCTUnwrap(defaultSession.currentSessionId))
        wait(for: [sent], timeout: 1)

        let event = try XCTUnwrap(eventManager.sentEvents.first)
        XCTAssertEqual(event.sessionId, defaultSession.currentSessionId)
        XCTAssertNil(event.attributes?["session.previous_id"])
        XCTAssertEqual(event.attributes?["screen.name"], .string("ScreenA"))

        // A long-running span of the replaced session ends later, whatever time has passed,
        // and still releases the replaced session's start
        Thread.sleep(forTimeInterval: 0.3)

        let sentForReplaced = expectSessionStart(from: eventManager)
        defaultSession.trackAcceptedTelemetry(forSessionId: replacedSessionId)
        wait(for: [sentForReplaced], timeout: 1)

        XCTAssertEqual(eventManager.sentEvents.last?.sessionId, replacedSessionId)
    }

    func testOldestHeldSessionStartIsDroppedBeyondLimit() throws {
        let (defaultSession, eventManager) = try buildSession(named: "heldLimitTest")
        let oldestSessionId = try XCTUnwrap(defaultSession.currentSessionId)

        // Rotate until the oldest start is pushed out, none of the sessions producing telemetry
        for _ in 0 ..< DefaultSession.maxHeldSessionStarts {
            defaultSession.rotateSession()
        }

        let notSent = expectSessionStart(from: eventManager, isInverted: true)
        defaultSession.trackAcceptedTelemetry(forSessionId: oldestSessionId)
        wait(for: [notSent], timeout: absenceTimeout)

        // The newest held start is still released
        let sent = expectSessionStart(from: eventManager)
        try defaultSession.trackAcceptedTelemetry(forSessionId: XCTUnwrap(defaultSession.currentSessionId))
        wait(for: [sent], timeout: 1)

        XCTAssertEqual(eventManager.sentEvents.first?.sessionId, defaultSession.currentSessionId)
    }

    func testTelemetryExportedAfterRotationReleasesStartOfReplacedSession() throws {
        let (defaultSession, eventManager) = try buildSession(named: "rotationLateTelemetryTest")

        let replacedSessionId = try XCTUnwrap(defaultSession.currentSessionId)
        let replacedSessionStart = defaultSession.currentSessionStart
        let agent = try XCTUnwrap(retainedAgents.last)

        agent.runtimeAttributes.updateScreenName("ScreenA")
        defaultSession.rotateSession()

        // Telemetry of the replaced session, buffered before the rotation, is exported afterwards
        let sentForReplaced = expectSessionStart(from: eventManager)
        defaultSession.trackAcceptedTelemetry(forSessionId: replacedSessionId)
        wait(for: [sentForReplaced], timeout: 1)

        let replacedEvent = try XCTUnwrap(eventManager.sentEvents.first)
        XCTAssertEqual(replacedEvent.sessionId, replacedSessionId)
        XCTAssertEqual(replacedEvent.timestamp, replacedSessionStart)

        // The new session still sends its own start
        let sentForCurrent = expectSessionStart(from: eventManager)
        try defaultSession.trackAcceptedTelemetry(forSessionId: XCTUnwrap(defaultSession.currentSessionId))
        wait(for: [sentForCurrent], timeout: 1)

        XCTAssertEqual(eventManager.sentEvents.count, 2)
        XCTAssertEqual(eventManager.sentEvents.last?.sessionId, defaultSession.currentSessionId)
    }

    func testSessionTooLongRotatesWithLinkedPreviousSession() throws {
        let clock = DefaultSessionTests.TestClock(now: Date())
        let (defaultSession, eventManager) = try buildSession(named: "sessionTooLongTest", clock: { clock.now })
        let previousSessionId = try XCTUnwrap(defaultSession.currentSessionId)

        // Pass the maximum length on the injected clock, then let one refresh rotate the session
        defaultSession.testMaxSessionLength = 0.5
        clock.advance(by: 1)
        defaultSession.refreshSession()

        let sent = expectSessionStart(from: eventManager)
        try defaultSession.trackAcceptedTelemetry(forSessionId: XCTUnwrap(defaultSession.currentSessionId))
        wait(for: [sent], timeout: 1)

        let event = try XCTUnwrap(eventManager.sentEvents.first)
        XCTAssertEqual(event.sessionId, defaultSession.currentSessionId)
        XCTAssertEqual(event.attributes?["session.previous_id"], .string(previousSessionId))
    }

    func testReleasedStartAllowsSessionReadsWhileSending() throws {
        let (defaultSession, eventManager) = try buildSession(named: "reentrantReleaseTest")
        let sessionId = try XCTUnwrap(defaultSession.currentSessionId)

        // The event manager reads the session while the session releases its start
        let sent = expectation(description: "session.start sent without a deadlock")
        var sessionIdsReadWhileSending: [String?] = []
        eventManager.sentEventHandler = { event in
            if event.name == "session.start" {
                sessionIdsReadWhileSending.append(defaultSession.currentSessionId)
                sent.fulfill()
            }
        }

        defaultSession.trackAcceptedTelemetry(forSessionId: sessionId)
        wait(for: [sent], timeout: 10)

        // A second release finds no held start; the barrier waits for it to run
        defaultSession.trackAcceptedTelemetry(forSessionId: sessionId)
        defaultSession.synchronized {}

        XCTAssertEqual(sessionIdsReadWhileSending, [sessionId])
        XCTAssertEqual(eventManager.sentEvents.filter { $0.name == "session.start" }.count, 1)
    }


    // MARK: - Through the real pipelines

    func testExportedSpanReleasesSessionStart() throws {
        let (defaultSession, eventManager) = try buildSession(named: "pipelineReleaseTest")

        let sent = expectSessionStart(from: eventManager)
        try exportSpan(through: eventManager)
        wait(for: [sent], timeout: 1)

        XCTAssertEqual(eventManager.sentEvents.first?.sessionId, defaultSession.currentSessionId)
    }

    func testSpanDroppedByInterceptorDoesNotReleaseSessionStart() throws {
        let (defaultSession, eventManager) = try buildSession(named: "pipelineDroppedTest", interceptor: { _ in nil })

        let notSent = expectSessionStart(from: eventManager, isInverted: true)
        try exportSpan(through: eventManager)

        wait(for: [notSent], timeout: absenceTimeout)
    }

    func testReleasedSessionStartIsSavedBeforeNextBatchExport() throws {
        let saved = expectation(description: "session.start exported")
        let (defaultSession, eventManager) = try buildSession(
            named: "persistedReleaseTest",
            interceptor: { span in
                if span.name == "session.start" {
                    saved.fulfill()
                }

                return span
            },
            eventManagerType: DefaultEventManager.self
        )

        try exportSpan(through: eventManager)

        // Batches are exported once a second, so the start arrives sooner only if it was saved right away
        wait(for: [saved], timeout: 0.5)
    }

    func testIndexedReplayDataReleasesSessionStart() throws {
        let (defaultSession, eventManager) = try buildSession(named: "replayReleaseTest")
        eventManager.sessionReplayIndexer = MockEventIndexer(isReady: true)

        let sent = expectSessionStart(from: eventManager)
        try publishReplayData(through: eventManager, after: XCTUnwrap(defaultSession.currentSessionStart))
        wait(for: [sent], timeout: 1)

        // Replay data also sends an isRecording event, so find the start event by name
        let event = try XCTUnwrap(eventManager.sentEvents.first { $0.name == "session.start" })
        XCTAssertEqual(event.sessionId, defaultSession.currentSessionId)
    }

    func testReplayDataNotIndexedDoesNotReleaseSessionStart() throws {
        let (defaultSession, eventManager) = try buildSession(named: "replayNotIndexedTest")
        eventManager.sessionReplayIndexer = MockEventIndexer(isReady: false)

        // This covers the replay data only. Its isRecording event is a span too, and in the agent it can
        // release the start even when indexing fails; MockEventManager records that event instead of sending it.
        let notSent = expectSessionStart(from: eventManager, isInverted: true)
        try publishReplayData(through: eventManager, after: XCTUnwrap(defaultSession.currentSessionStart))

        wait(for: [notSent], timeout: absenceTimeout)
    }


    // MARK: - Helpers

    /// Builds a session linked to an agent whose event manager records sent events.
    private func buildSession(
        named name: String,
        interceptor: ((SpanData) -> SpanData?)? = nil,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) throws -> (DefaultSession, MockEventManager) {
        try buildSession(named: name, interceptor: interceptor, eventManagerType: MockEventManager.self, clock: clock)
    }

    /// Builds a session linked to an agent with an event manager of the given type.
    ///
    /// The agent builder activates the session, so the session exists and holds its start before the
    /// event manager is set; the start is sent only when it is released.
    private func buildSession<Manager: DefaultEventManager>(
        named name: String,
        interceptor: ((SpanData) -> SpanData?)?,
        eventManagerType _: Manager.Type,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) throws -> (DefaultSession, Manager) {
        // Without an endpoint, the exporter writes to pending storage and creates no background `URLSession`.
        // Creating one blocks the export queue until `nsurlsessiond` replies, which on a simulator that has
        // just started takes longer than the waits below.
        let configuration = ConfigurationTestBuilder.buildDefaultWithoutEndpoint().spanInterceptor(interceptor)
        let defaultSession = DefaultSession(
            sessionsModel: SessionsModel(storage: UserDefaultsStorageTestBuilder.buildCleanStorage(named: name)),
            clock: clock,
            applicationActivity: { .active },
            scheduleDeadline: { _, _ in nil }
        )

        let agent = try AgentTestBuilder.build(with: configuration, session: defaultSession)

        // The event manager registers its pipeline as the global one. Instrumentation that other tests
        // left running (for example their remote configuration requests) would then end spans in this
        // pipeline, with this session's ID, and release its held starts. So the globals are put back.
        let globals = OpenTelemetryGlobals()
        let eventManager = try Manager(with: configuration, agent: agent)
        globals.restore()
        agent.eventManager = eventManager
        retainedAgents.append(agent)
        stopAtTeardown(agent)

        return (defaultSession, eventManager)
    }

    /// Returns an expectation fulfilled when the event manager sends a session start event.
    private func expectSessionStart(from eventManager: MockEventManager, isInverted: Bool = false) -> XCTestExpectation {
        let sessionStart = expectation(description: isInverted ? "session.start not sent" : "session.start sent")
        sessionStart.isInverted = isInverted

        eventManager.sentEventHandler = { event in
            if event.name == "session.start" {
                sessionStart.fulfill()
            }
        }

        return sessionStart
    }

    /// Ends one span on the event manager's tracer and waits until it is exported.
    private func exportSpan(through eventManager: DefaultEventManager) throws {
        let traceProcessor = eventManager.concreteTraceProcessor
        let tracer = traceProcessor.tracerProvider.get(instrumentationName: "test")

        tracer.spanBuilder(spanName: "span").startSpan().end()

        // A force flush from the main thread doesn't wait, so wait for the write to finish
        let exported = expectation(description: "span exported")
        traceProcessor.persistBufferedSpans(timeout: 5) { _ in
            exported.fulfill()
        }
        wait(for: [exported], timeout: 5)
    }

    /// Publishes Session Replay data recorded just after the session started.
    private func publishReplayData(through eventManager: DefaultEventManager, after sessionStart: Date) {
        // Replay data is matched to a session by time, so it starts just after the session did
        let startMs = Int((sessionStart.timeIntervalSince1970 + 0.01) * 1_000.0)
        let metadata = Metadata(startUnixMs: startMs, endUnixMs: startMs + 1)

        eventManager.publish(data: Data([0]), metadata: metadata) { _ in }
    }
}
