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

/// The publish-time decision survives a session change, delayed conversion and the attribute limit.
final class SessionlessCustomEventPipelineTests: XCTestCase {

    func testDelayedEventsKeepPublicationSessionAndActivity() throws {
        restoreOpenTelemetryGlobalsAtTeardown()
        let first = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        let second = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        var ids = [first, second].makeIterator()
        let fixture = try SessionLifecycleFixture(activity: .background, idGenerator: { ids.next() ?? "" })
        stopAtTeardown(fixture.agent)
        let recorder = RecordingTraceExporter()
        let configuration = ConfigurationTestBuilder.buildDefaultWithoutEndpoint()
            .spanInterceptor { span in
                _ = recorder.export(spans: [span], explicitTimeout: nil)
                return nil
            }
        let eventManager = try DefaultEventManager(with: configuration, agent: fixture.agent)
        fixture.agent.eventManager = eventManager
        fixture.session.activate()
        XCTAssertNil(fixture.session.currentSessionId)

        let gate = try XCTUnwrap(eventManager.logEventProcessor as? OTLPLogToSpanEventProcessor)
        let blocked = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        gate.enqueueWorkForTesting {
            blocked.signal()
            XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
        }
        defer { release.signal() }
        XCTAssertEqual(blocked.wait(timeout: .now() + 5), .success)

        let published = expectation(description: "The three custom events were converted")
        published.expectedFulfillmentCount = 3
        trackAcrossSessions(in: fixture, eventManager: eventManager, published: published)
        let secondActivity = fixture.clock.now
        XCTAssertEqual(fixture.session.currentSessionId, second)
        release.signal()

        wait(for: [published], timeout: 10)
        flushBufferedSpans(of: eventManager)

        // The ordinary control is named. The oversized event can use the converter's fallback name.
        let seen = recorder.spans.filter { ["absent", "first", "second", "splunk.log"].contains($0.name) }
        XCTAssertEqual(seen.count, 2)
        XCTAssertEqual(Set(seen.compactMap { $0.attributes["session.id"] }), [.string(first), .string(second)])
        XCTAssertEqual(seen.first(where: { $0.name == "second" })?.attributes["session.id"], .string(second))
        XCTAssertEqual(fixture.session.currentSessionLastActivity, secondActivity)
    }


    // MARK: - Helpers

    private func trackAcrossSessions(
        in fixture: SessionLifecycleFixture,
        eventManager: DefaultEventManager,
        published: XCTestExpectation
    ) {
        let module = CustomTrackingInternal()
        let clock = fixture.clock
        module.onPublishBlock = { metadata, data in
            var metadata = metadata
            metadata.timestamp = clock.now
            eventManager.publish(data: data, metadata: metadata) { processed in
                XCTAssertTrue(processed)
                published.fulfill()
            }
        }

        var payload = Dictionary(uniqueKeysWithValues: (0 ..< 160).map { ("attribute.\($0)", EventAttributeValue.int($0)) })
        payload["session.id"] = .string("0123456789abcdef0123456789abcdef")
        module.track(SplunkTrackableEvent(eventName: "absent", attributes: payload))

        fixture.enterForeground()
        fixture.becomeActive()
        clock.advance(by: 20)
        module.track(SplunkTrackableEvent(eventName: "first", attributes: payload))

        clock.advance(by: -40)
        fixture.session.rotateSession()
        clock.advance(by: 1)
        module.track(SplunkTrackableEvent(eventName: "second", attributes: [:]))
    }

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
