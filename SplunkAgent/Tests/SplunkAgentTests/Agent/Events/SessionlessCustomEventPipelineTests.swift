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
import OpenTelemetryApi
import SplunkCommon
import XCTest

@testable import SplunkAgent
@testable import SplunkCustomTracking
@testable import SplunkOpenTelemetry

/// A custom event tracked with no session is not exported, even if the app comes to the foreground and
/// a session starts, and even if the app puts its own `session.id` on the event.
///
/// The event goes through the module and the agent's event manager into the agent's trace pipeline. The
/// span interceptor runs after the session policy, so it sees exactly the spans the policy let through.
final class SessionlessCustomEventPipelineTests: XCTestCase {

    // MARK: - Static constants

    private static let callerSessionId = "0123456789abcdef0123456789abcdef"
    private static let sessionlessName = "sessionless-custom-event"
    private static let keptName = "kept-custom-event"


    // MARK: - Tests

    /// A custom event tracked with no session is not exported after the app comes to the foreground,
    /// even if the app sets its own `session.id` on it.
    func testSessionlessEventNotExported() throws {
        let originalTracerProvider = OpenTelemetry.instance.tracerProvider
        addTeardownBlock {
            OpenTelemetry.registerTracerProvider(tracerProvider: originalTracerProvider)
        }

        // The application was launched in the background, so there is no session yet.
        let activity = DefaultSessionTests.TestActivity(.background)
        let notificationCenter = NotificationCenter()
        let session = DefaultSession(
            sessionsModel: SessionsModel(storage: UserDefaultsStorageTestBuilder.buildCleanStorage(named: UUID().uuidString)),
            notificationCenter: notificationCenter,
            applicationActivity: { activity.value },
            scheduleDeadline: { _, _ in nil }
        )

        let interceptedNames = InterceptedNames()
        var configuration = try ConfigurationTestBuilder.buildDefault()
        configuration.spanInterceptor = { span in
            interceptedNames.append(span.name)

            return span
        }

        let agent = try AgentTestBuilder.build(with: configuration, session: session)
        let eventManager = try DefaultEventManager(with: configuration, agent: agent)
        agent.eventManager = eventManager
        XCTAssertNil(session.currentSessionId)

        let module = CustomTrackingInternal()
        let published = expectation(description: "Events published")
        published.expectedFulfillmentCount = 2
        module.onPublishBlock = { metadata, data in
            eventManager.publish(data: data, metadata: metadata) { _ in published.fulfill() }
        }

        // No session: the app's own session.id does not help.
        module.track(
            SplunkTrackableEvent(
                eventName: Self.sessionlessName,
                attributes: ["session.id": .string(Self.callerSessionId)]
            )
        )

        // Brings the application to the foreground the way UIKit reports it after a background launch.
        notificationCenter.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        activity.value = .active
        notificationCenter.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertNotNil(session.currentSessionId)

        // A control event in the same pipeline proves that events reach the interceptor at all.
        module.track(SplunkTrackableEvent(eventName: Self.keptName, attributes: [:]))

        wait(for: [published], timeout: 10)

        flushBufferedSpans(of: eventManager)

        // The pipeline is the global tracer provider while the test runs, so other tests' spans are ignored here.
        let seen = interceptedNames.value.filter { [Self.sessionlessName, Self.keptName].contains($0) }

        XCTAssertEqual(seen, [Self.keptName], "The event tracked with no session reached the interceptor, so it was exported")
    }


    // MARK: - Helpers

    /// Drains the in-memory batch through the session policy and the interceptor.
    private func flushBufferedSpans(of eventManager: DefaultEventManager) {
        let flushed = expectation(description: "Buffered spans flushed")
        let traceProcessor = eventManager.concreteTraceProcessor

        DispatchQueue.global(qos: .utility)
            .async {
                if traceProcessor.forceFlushBufferedSpans(timeout: 5) == .success {
                    flushed.fulfill()
                }
            }

        wait(for: [flushed], timeout: 10)
    }
}


/// Collects the names of the spans the interceptor sees.
///
/// Safe as `@unchecked Sendable` because every access to `storedValue` holds `lock`. Under Swift 6 it
/// would become an actor or hold its state in a `Mutex`.
private final class InterceptedNames: @unchecked Sendable {
    private let lock = NSLock()
    private var storedValue: [String] = []

    var value: [String] {
        lock.lock()
        defer { lock.unlock() }

        return storedValue
    }

    func append(_ name: String) {
        lock.lock()
        defer { lock.unlock() }

        storedValue.append(name)
    }
}
