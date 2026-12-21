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

import OpenTelemetryApi
import OpenTelemetrySdk
import SplunkCommon
import SplunkOpenTelemetry
import XCTest

@testable import SplunkAgent

/// Checks that telemetry recorded without a session never moves `lastActivity`.
///
/// Activity reaches the session through `OTLPAttributesSpanProcessor.onStart`, which tracks every
/// span's start time. These tests drive that processor. Sessionless timestamps are later than the
/// start of the next session, so a value that leaked into that session would be visible.
final class SessionlessActivityTests: XCTestCase {

    // MARK: - Before the first activation

    func testActivityBeforeActivationSkipsFirst() throws {
        let fixture = Fixture(activity: .inactive)
        let start = fixture.clock.now

        // The span processor exists before the agent activates the session
        XCTAssertNil(fixture.recordSpan(startingAt: start + 100))
        XCTAssertNil(fixture.session.currentSessionLastActivity)
        XCTAssertNil(fixture.session.currentSessionSnapshot)

        let agent = try AgentTestBuilder.build(
            with: ConfigurationTestBuilder.buildDefault(),
            session: fixture.session
        )

        // Activated while inactive, so there is still no session
        XCTAssertNil(fixture.recordSpan(startingAt: start + 200))
        try assertLastActivity(nil, of: fixture.session, agent: agent)
        XCTAssertTrue(fixture.model.sessions.isEmpty)

        fixture.clock.advance(by: 50)
        fixture.activity.value = .active
        fixture.post(UIApplication.didBecomeActiveNotification)

        let firstStart = try XCTUnwrap(fixture.session.currentSessionStart)
        XCTAssertEqual(firstStart, start + 50)
        XCTAssertEqual(fixture.session.currentSessionId, "session-1")
        try assertLastActivity(firstStart, of: fixture.session, agent: agent)

        fixture.clock.advance(by: 10)
        XCTAssertEqual(fixture.recordSpan(startingAt: fixture.clock.now), "session-1")
        try assertLastActivity(firstStart + 10, of: fixture.session, agent: agent)
    }

    func testActivityOnlyUpdatesTheExpectedSession() throws {
        let fixture = Fixture(activity: .active)
        let agent = try AgentTestBuilder.build(
            with: ConfigurationTestBuilder.buildDefault(),
            session: fixture.session
        )
        let previousId = try XCTUnwrap(fixture.session.currentSessionId)

        fixture.clock.advance(by: 10)
        fixture.session.rotateSession()
        let currentId = try XCTUnwrap(fixture.session.currentSessionId)
        XCTAssertNotEqual(currentId, previousId)
        let currentStart = try XCTUnwrap(fixture.session.currentSessionStart)

        // Choose an event later than the new session's start so a stale update would be visible.
        let activityTime = currentStart + 30
        fixture.session.trackActivity(at: activityTime, sessionId: previousId)
        try assertLastActivity(currentStart, of: fixture.session, agent: agent)

        fixture.session.trackActivity(at: activityTime, sessionId: currentId)
        try assertLastActivity(activityTime, of: fixture.session, agent: agent)
    }


    // MARK: - After a background expiry

    func testActivityAfterExpiryReachesNoSession() throws {
        let fixture = Fixture(activity: .active)
        let agent = try AgentTestBuilder.build(
            with: ConfigurationTestBuilder.buildDefault(),
            session: fixture.session
        )
        let start = try XCTUnwrap(fixture.session.currentSessionStart)
        XCTAssertEqual(fixture.session.currentSessionId, "session-1")
        try assertLastActivity(start, of: fixture.session, agent: agent)

        // Activity during the session moves its last activity, in the foreground and in the background
        fixture.clock.advance(by: 10)
        XCTAssertEqual(fixture.recordSpan(startingAt: fixture.clock.now), "session-1")
        try assertLastActivity(start + 10, of: fixture.session, agent: agent)

        fixture.clock.advance(by: 10)
        fixture.activity.value = .background
        fixture.post(UIApplication.didEnterBackgroundNotification)

        fixture.clock.advance(by: 10)
        XCTAssertEqual(fixture.recordSpan(startingAt: fixture.clock.now), "session-1")
        try assertLastActivity(start + 30, of: fixture.session, agent: agent)

        // The grace period ends 900 seconds after the background entry at start + 20. The refresh
        // notices it while the app is still in the background.
        fixture.clock.advance(by: 891)
        fixture.session.refreshSession()

        XCTAssertNil(fixture.session.currentSessionId)
        let ended = try XCTUnwrap(fixture.model.sessions.first)
        XCTAssertEqual(ended.id, "session-1")
        XCTAssertEqual(ended.closed, true)
        XCTAssertEqual(ended.end, start + 920)

        // Sessionless activity: a late span backdated into the ended session, one at the current
        // time, and one later than the next session will start.
        for timestamp in [start + 500, fixture.clock.now, start + 2_000] {
            XCTAssertNil(fixture.recordSpan(startingAt: timestamp))
            try assertLastActivity(nil, of: fixture.session, agent: agent)
        }

        XCTAssertEqual(fixture.model.sessions, [ended])
        XCTAssertNil(fixture.session.sessionId(for: start + 921))
        XCTAssertNil(fixture.session.sessionId(for: start + 2_000))

        // Returning to the foreground ends nothing and creates nothing until the app is active
        fixture.clock.advance(by: 79)
        fixture.post(UIApplication.willEnterForegroundNotification)
        XCTAssertNil(fixture.session.enterBackground)
        XCTAssertNil(fixture.recordSpan(startingAt: start + 1_500))
        try assertLastActivity(nil, of: fixture.session, agent: agent)

        fixture.activity.value = .active
        fixture.post(UIApplication.didBecomeActiveNotification)

        let nextStart = try XCTUnwrap(fixture.session.currentSessionStart)
        XCTAssertEqual(nextStart, start + 1_000)
        XCTAssertEqual(fixture.session.currentSessionId, "session-2")
        try assertLastActivity(nextStart, of: fixture.session, agent: agent)
        XCTAssertEqual(fixture.model.sessions.first, ended)

        fixture.clock.advance(by: 5)
        XCTAssertEqual(fixture.recordSpan(startingAt: fixture.clock.now), "session-2")
        try assertLastActivity(nextStart + 5, of: fixture.session, agent: agent)
        XCTAssertEqual(fixture.model.sessions.first, ended)
    }
}


extension SessionlessActivityTests {

    // MARK: - Fixture

    /// A session manager whose activity arrives through the production span processor.
    ///
    /// Session expiry keeps its production scheduling, which calls back on the main thread. These
    /// tests run synchronously on the main thread, so those calls cannot interleave, and every expiry
    /// here is driven explicitly through the injected clock.
    ///
    /// The timeout and maximum length are fixed here because agents built for tests share stored
    /// remote configuration, which another test can leave with different limits.
    final class Fixture {
        let session: DefaultSession
        let model: SessionsModel
        let clock: TestClock
        let activity: TestActivity
        let recorder: RecordingSpanProcessor

        private let notificationCenter: NotificationCenter
        private let tracer: Tracer

        /// Kept alive here because the span processor holds it `unowned`.
        private let attributes: SessionIdAttributes

        init(activity: ApplicationActivity) {
            let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: UUID().uuidString)
            let model = SessionsModel(storage: storage)
            let clock = TestClock()
            let currentActivity = TestActivity(activity)
            let notificationCenter = NotificationCenter()
            let ids = TestIdGenerator()

            let session = DefaultSession(
                sessionsModel: model,
                clock: { clock.now },
                idGenerator: ids.make,
                notificationCenter: notificationCenter,
                applicationActivity: { currentActivity.value }
            )
            session.testSessionTimeout = 900
            session.testMaxSessionLength = 14_400

            let attributes = SessionIdAttributes(session: session)
            let recorder = RecordingSpanProcessor()
            let tracerProvider = TracerProviderBuilder()
                .add(spanProcessor: OTLPAttributesSpanProcessor(with: attributes, activityTracker: session))
                .add(spanProcessor: recorder)
                .build()

            self.session = session
            self.model = model
            self.clock = clock
            self.activity = currentActivity
            self.recorder = recorder
            self.notificationCenter = notificationCenter
            self.attributes = attributes
            tracer = tracerProvider.get(instrumentationName: "sessionless-activity-tests")
        }

        func post(_ name: Notification.Name) {
            notificationCenter.post(name: name, object: nil)
        }

        /// Starts and ends a span at the timestamp and returns the session ID it was stamped with.
        func recordSpan(startingAt timestamp: Date) -> String? {
            let span = tracer.spanBuilder(spanName: "activity")
                .setStartTime(time: timestamp)
                .startSpan()
            span.end(time: timestamp)

            guard case let .string(sessionId) = recorder.endedSpans.last?.attributes["session.id"] else {
                return nil
            }

            return sessionId
        }
    }

    /// Supplies `session.id` the way `DefaultRuntimeAttributes` does, omitting it with no session.
    ///
    /// A stub lets the span processor exist before the agent activates the session.
    final class SessionIdAttributes: RuntimeAttributes {
        private let session: DefaultSession

        var all: [String: Any] {
            guard let sessionId = session.currentSessionId else {
                return [:]
            }

            return ["session.id": sessionId]
        }

        init(session: DefaultSession) {
            self.session = session
        }
    }

    final class TestClock {
        private(set) var now = Date()

        func advance(by interval: TimeInterval) {
            now = now.addingTimeInterval(interval)
        }
    }

    final class TestActivity {
        var value: ApplicationActivity

        init(_ value: ApplicationActivity) {
            self.value = value
        }
    }

    final class TestIdGenerator {
        private var next = 0

        func make() -> String {
            next += 1
            return "session-\(next)"
        }
    }


    // MARK: - Assertions

    /// Asserts the last activity on every surface that reports it.
    ///
    /// `nil` means there is no current session, so every surface reports none.
    func assertLastActivity(
        _ expected: Date?,
        of session: DefaultSession,
        agent: SplunkRum,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let expectedMilliseconds = expected.map { Int64($0.timeIntervalSince1970 * 1_000) }

        XCTAssertEqual(session.currentSessionLastActivity, expected, file: file, line: line)
        XCTAssertEqual(session.currentSessionSnapshot?.lastActivity, expected, file: file, line: line)
        XCTAssertEqual(agent.session.state.lastActivity, expectedMilliseconds, file: file, line: line)

        guard let expectedMilliseconds else {
            XCTAssertNil(agent.session.metadata, file: file, line: line)
            return
        }

        let metadataString = try XCTUnwrap(agent.session.metadata, file: file, line: line)
        let jsonData = try XCTUnwrap(Data(base64Encoded: metadataString), file: file, line: line)
        let metadata = try JSONDecoder().decode(SessionMetadata.self, from: jsonData)
        XCTAssertEqual(metadata.sessionLastActivity, expectedMilliseconds, file: file, line: line)
    }
}
