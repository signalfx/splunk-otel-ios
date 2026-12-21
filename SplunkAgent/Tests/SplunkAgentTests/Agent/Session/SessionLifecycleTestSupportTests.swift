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
import Foundation
import SplunkCommon
import XCTest

@testable import SplunkAgent
@testable import SplunkCustomTracking

/// The recording event manager and the fixture of `SessionLifecycleTestSupport.swift` do what the
/// lifecycle tests rely on: they record each `session.start` and nothing else.
final class SessionLifecycleTestSupportTests: XCTestCase {

    // MARK: - Event manager

    /// A released held start reaches the log with its previous session ID, or `-` without one.
    func testReleasedStartsAreLoggedWithPreviousId() throws {
        let fixture = try SessionLifecycleFixture(activity: .active)
        fixture.session.activate()
        fixture.session.rotateSession(previousSessionId: "session-1")

        fixture.session.trackAcceptedTelemetry(forSessionId: "session-1")
        fixture.session.trackAcceptedTelemetry(forSessionId: "session-2")
        // Both releases run on the session's queue, before this read
        fixture.session.synchronized {}

        XCTAssertEqual(
            fixture.log.entries.filter { $0.hasPrefix("start:") },
            ["start:session-1 previous:-", "start:session-2 previous:session-1"]
        )
    }

    /// An event that is not a `session.start` leaves no entry.
    func testOtherEventLeavesNoEntry() {
        let log = SessionLifecycleLog()
        let manager = SessionLifecycleEventManager(log: log)
        let event = CustomTrackingDataEvent(
            metadata: CustomTrackingMetadata(),
            data: CustomTrackingData(name: "purchase", component: "custom", attributes: [:]),
            sessionId: "session-1"
        )

        manager.sendEvent(event, persistImmediately: true)

        XCTAssertTrue(log.entries.isEmpty)
    }

    /// The processors, `publish(data:metadata:completion:)` and the protocol initializer discard what they get, and
    /// each one calls its completion with success.
    func testDiscardingMembersCompleteWithSuccess() throws {
        let fixture = try SessionLifecycleFixture(activity: .active)
        let manager = try SessionLifecycleEventManager(
            with: ConfigurationTestBuilder.buildDefault(),
            agent: fixture.agent
        )
        let event = SessionStartEvent(timestamp: Date(), sessionId: "session-1", previousSessionId: nil, screenName: nil)
        var results: [Bool] = []

        manager.logEventProcessor.sendEvent(event) { results.append($0) }
        manager.logEventProcessor.sendEvent(event: event, immediateProcessing: true) { results.append($0) }
        manager.publish(data: CustomTrackingData(name: "purchase", component: "custom", attributes: [:]), metadata: CustomTrackingMetadata()) {
            results.append($0)
        }

        XCTAssertEqual(results, [true, true, true])
    }


    // MARK: - Fixture

    /// A transition notification whose object is not a `SessionTransition` leaves no entry.
    func testUnrelatedTransitionNotificationLeavesNoEntry() throws {
        let fixture = try SessionLifecycleFixture(activity: .active)

        fixture.center.post(name: DefaultSession.sessionTransitionNotification, object: "not a transition")

        XCTAssertTrue(fixture.log.entries.isEmpty)
    }
}
