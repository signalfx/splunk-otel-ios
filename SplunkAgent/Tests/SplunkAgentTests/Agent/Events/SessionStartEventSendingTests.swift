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

/// The `session.start` event held at each session creation, rotation and replacement, and sent with
/// the session's first accepted telemetry: its session ID, its timestamp and `session.previous_id`.
final class SessionStartEventSendingTests: XCTestCase {

    // MARK: - Foreground-aware mode

    func testFirstSessionHoldsStartFromAppActivation() throws {
        let fixture = try makeFixture(activity: .inactive)

        fixture.session.activate()
        fixture.enterForeground(reading: .inactive)

        XCTAssertTrue(recorder.sessionStartEvents.isEmpty)

        fixture.becomeActive()

        XCTAssertTrue(recorder.sessionStartEvents.isEmpty)

        release(["session-1"], in: fixture)

        let started = try XCTUnwrap(recorder.sessionStartEvents.first)
        XCTAssertEqual(recorder.sessionStartEvents.count, 1)
        XCTAssertEqual(started.sessionId, "session-1")
        XCTAssertEqual(started.timestamp, try startOfSession("session-1", in: fixture))
        XCTAssertNil(started.attributes?["session.previous_id"])
    }

    func testMaxLengthRotationSendsLinkedStart() throws {
        let fixture = try makeFixture(activity: .active)
        fixture.session.activate()

        fixture.clock.advance(by: 14_401)
        fixture.runDueDeadlines()
        release(["session-1", "session-2"], in: fixture)

        XCTAssertEqual(recorder.sessionStartEvents.map(\.sessionId), ["session-1", "session-2"])

        let rotated = try XCTUnwrap(recorder.sessionStartEvents.last)
        XCTAssertEqual(rotated.timestamp, try startOfSession("session-2", in: fixture))
        XCTAssertEqual(rotated.attributes?["session.previous_id"], .string("session-1"))
    }

    func testConcurrentTelemetrySendsStartsOnce() throws {
        let fixture = try makeFixture(activity: .active)
        // Keep the session's weak owner alive until the recorder has seen the events.
        defer { withExtendedLifetime(fixture) {} }
        let session = fixture.session
        session.activate()

        fixture.clock.advance(by: 14_401)
        fixture.runDueDeadlines()

        let sessionIds = ["session-1", "session-2"]
        XCTAssertEqual(heldSessionIds(in: fixture), sessionIds)
        XCTAssertTrue(recorder.sessionStartEvents.isEmpty)

        let workers = DispatchQueue.global()
        let submissions = DispatchGroup()

        // Hold the session queue until all workers have submitted competing releases.
        let submitted = session.synchronized {
            for _ in 0 ..< 8 {
                workers.async(group: submissions) {
                    for sessionId in sessionIds {
                        session.trackAcceptedTelemetry(forSessionId: sessionId)
                    }
                }
            }

            return submissions.wait(timeout: .now() + 5)
        }
        guard submitted == .success else {
            XCTFail("Telemetry workers did not finish submitting")
            return
        }

        // Wait for the recorder to see all queued releases, including any duplicates.
        let drained = DispatchSemaphore(value: 0)
        workers.async {
            session.synchronized {}
            drained.signal()
        }
        guard drained.wait(timeout: .now() + 5) == .success else {
            XCTFail("Session queue did not finish handling accepted telemetry")
            return
        }

        let sentIds = try recorder.sessionStartEvents.map { try XCTUnwrap($0.sessionId) }
        XCTAssertEqual(sentIds.sorted(), sessionIds)
    }

    func testReplacementAfterTimeoutStartsUnlinked() throws {
        let fixture = try makeFixture(activity: .active)
        fixture.session.activate()
        fixture.enterBackground()

        fixture.clock.advance(by: 901)
        fixture.runDueDeadlines()
        release(["session-1"], in: fixture)

        XCTAssertEqual(recorder.sessionStartEvents.map(\.sessionId), ["session-1"])

        fixture.enterForeground()
        fixture.becomeActive()
        release(["session-2"], in: fixture)

        XCTAssertEqual(recorder.sessionStartEvents.map(\.sessionId), ["session-1", "session-2"])

        let replacement = try XCTUnwrap(recorder.sessionStartEvents.last)
        XCTAssertEqual(replacement.timestamp, try startOfSession("session-2", in: fixture))
        XCTAssertNil(replacement.attributes?["session.previous_id"])
    }

    func testTerminationSendsNoSessionStart() throws {
        let fixture = try makeFixture(activity: .active)
        fixture.session.activate()
        let countBefore = recorder.events.count

        fixture.terminate()

        // Termination holds no new start and sends none; session 1's start stays held.
        XCTAssertEqual(heldSessionIds(in: fixture), ["session-1"])
        XCTAssertTrue(recorder.sessionStartEvents.isEmpty)
        XCTAssertEqual(recorder.events.count, countBefore)
    }


    // MARK: - Compatibility mode

    func testCompatStartAtActivationAndTimeout() throws {
        let fixture = try makeFixture(activity: .background, allowBackgroundSessionCreation: true)

        fixture.session.activate()
        release(["session-1"], in: fixture)

        let first = try XCTUnwrap(recorder.sessionStartEvents.first)
        XCTAssertEqual(recorder.sessionStartEvents.count, 1)
        XCTAssertEqual(first.sessionId, "session-1")
        XCTAssertEqual(first.timestamp, try startOfSession("session-1", in: fixture))
        XCTAssertNil(first.attributes?["session.previous_id"])

        fixture.enterBackground()
        fixture.clock.advance(by: 901)
        fixture.runDueDeadlines()
        release(["session-2"], in: fixture)

        XCTAssertEqual(recorder.sessionStartEvents.map(\.sessionId), ["session-1", "session-2"])

        let rotated = try XCTUnwrap(recorder.sessionStartEvents.last)
        XCTAssertEqual(rotated.timestamp, try startOfSession("session-2", in: fixture))
        XCTAssertNil(rotated.attributes?["session.previous_id"])
    }


    // MARK: - Helpers

    private let recorder = RecordingEventManager()

    private func makeFixture(
        activity: ApplicationActivity,
        allowBackgroundSessionCreation: Bool = false
    ) throws -> SessionLifecycleFixture {
        let fixture = try SessionLifecycleFixture(
            activity: activity,
            allowBackgroundSessionCreation: allowBackgroundSessionCreation
        )
        fixture.agent.eventManager = recorder

        return fixture
    }

    /// Releases the held starts of the sessions, as their first accepted telemetry does, and waits
    /// until the session's queue has handled the releases.
    private func release(_ sessionIds: [String], in fixture: SessionLifecycleFixture) {
        for sessionId in sessionIds {
            fixture.session.trackAcceptedTelemetry(forSessionId: sessionId)
        }

        fixture.session.synchronized {}
    }

    /// The IDs of the held starts, oldest first, read through the session's queue.
    private func heldSessionIds(in fixture: SessionLifecycleFixture) -> [String] {
        fixture.session.synchronized { fixture.session.pendingSessionStarts.map(\.session.id) }
    }

    private func startOfSession(_ id: String, in fixture: SessionLifecycleFixture) throws -> Date {
        try XCTUnwrap(fixture.model.sessions.first { $0.id == id }?.start)
    }
}
