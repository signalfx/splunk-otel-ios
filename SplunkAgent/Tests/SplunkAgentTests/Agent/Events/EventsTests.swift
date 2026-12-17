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

import CiscoSessionReplay
import Foundation
import XCTest

@testable import SplunkAgent
@testable import SplunkCommon
@testable import SplunkOpenTelemetry

final class EventsTests: XCTestCase {

    // MARK: - Private

    private var agent: SplunkRum?


    // MARK: - Setup

    override func setUpWithError() throws {
        restoreOpenTelemetryGlobalsAtTeardown()

        // Setup Agent against a mock server
        let configuration = try ConfigurationTestBuilder.buildDefault()
        let mockAgent = try AgentTestBuilder.build(with: configuration)
        mockAgent.eventManager = try DefaultEventManager(with: configuration, agent: mockAgent)
        stopAtTeardown(mockAgent)

        // Use mock agent
        agent = mockAgent
    }

    override func tearDown() {
        agent = nil

        super.tearDown()
    }


    // MARK: - Testing Event manual events

    func testSessionReplayDataEvent() throws {
        let event = try SessionReplayTestBuilder.buildDataEvent()

        let requestExpectation = XCTestExpectation(description: "Send request")

        let eventManager = try XCTUnwrap(agent?.eventManager as? DefaultEventManager)
        let sessionReplayProcessor = eventManager.sessionReplayProcessor

        sessionReplayProcessor.sendEvent(
            event,
            completion: { _ in
                requestExpectation.fulfill()
            }
        )

        let processedEvent = try XCTUnwrap(sessionReplayProcessor.storedLastProcessedEvent)
        try checkEventAttributes(processedEvent)
        try checkEventProperties(processedEvent)

        XCTAssertEqual(processedEvent.name, "session_replay_data")

        wait(for: [requestExpectation], timeout: 10)
    }

    func testSessionReplayDataEventUserActivityInMetadata() throws {
        let timestamps = [1_700_000_000_000, 1_700_000_001_000, 1_700_000_002_000]
        let event = try SessionReplayTestBuilder.buildDataEvent(userActivity: timestamps)

        let eventManager = try XCTUnwrap(agent?.eventManager as? DefaultEventManager)
        let sessionReplayProcessor = eventManager.sessionReplayProcessor

        let requestExpectation = XCTestExpectation(description: "Send request")
        sessionReplayProcessor.sendEvent(event) { _ in requestExpectation.fulfill() }

        let processedEvent = try XCTUnwrap(sessionReplayProcessor.storedLastProcessedEvent)
        let metadataValue = try XCTUnwrap(processedEvent.attributes?["segmentMetadata"])
        let metadataData = try XCTUnwrap(metadataValue.description.data(using: .utf8))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: metadataData) as? [String: Any])
        let userActivity = try XCTUnwrap(json["userActivity"] as? [NSNumber]).map(\.intValue)

        XCTAssertEqual(userActivity, timestamps)

        wait(for: [requestExpectation], timeout: 10)
    }

    func testSessionReplayDataEventEmptyUserActivityInMetadata() throws {
        let event = try SessionReplayTestBuilder.buildDataEvent(userActivity: [])

        let eventManager = try XCTUnwrap(agent?.eventManager as? DefaultEventManager)
        let sessionReplayProcessor = eventManager.sessionReplayProcessor

        let requestExpectation = XCTestExpectation(description: "Send request")
        sessionReplayProcessor.sendEvent(event) { _ in requestExpectation.fulfill() }

        let processedEvent = try XCTUnwrap(sessionReplayProcessor.storedLastProcessedEvent)
        let metadataValue = try XCTUnwrap(processedEvent.attributes?["segmentMetadata"])
        let metadataData = try XCTUnwrap(metadataValue.description.data(using: .utf8))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: metadataData) as? [String: Any])
        let userActivity = try XCTUnwrap(json["userActivity"] as? [NSNumber]).map(\.intValue)

        XCTAssertTrue(userActivity.isEmpty)

        wait(for: [requestExpectation], timeout: 10)
    }

    func testPublishedReplayDataUsesCurrentHybridFrameworkAttributes() throws {
        let agent = try XCTUnwrap(agent)
        let eventManager = try XCTUnwrap(agent.eventManager as? DefaultEventManager)
        eventManager.sessionReplayIndexer = MockEventIndexer(isReady: true)

        let keys = [
            "app.framework.rn.version",
            "app.framework.flutter.version",
            "splunk.app.framework.rn.version",
            "splunk.app.framework.flutter.version"
        ]

        for key in keys {
            agent.globalAttributes[string: key] = "1.0"
            defer { agent.globalAttributes[string: key] = nil }

            let metadata = try publishReplayMetadata(through: eventManager, sessionStart: XCTUnwrap(agent.currentSession.currentSessionStart))
            XCTAssertEqual(metadata["displayWireframe"] as? Bool, false, key)
        }

        let nativeMetadata = try publishReplayMetadata(through: eventManager, sessionStart: XCTUnwrap(agent.currentSession.currentSessionStart))
        XCTAssertNil(nativeMetadata["displayWireframe"])
    }


    // MARK: - Testing immediate and background processing

    func testImmediateProcessing() throws {
        let event = try SessionReplayTestBuilder.buildDataEvent()
        let requestExpectation = XCTestExpectation(description: "Send request")

        let eventManager = try XCTUnwrap(agent?.eventManager as? DefaultEventManager)
        let sessionReplayProcessor = eventManager.sessionReplayProcessor

        sessionReplayProcessor.sendEvent(
            event: event,
            immediateProcessing: true,
            completion: { success in
                XCTAssert(success)

                requestExpectation.fulfill()
            }
        )

        XCTAssertNotNil(sessionReplayProcessor.storedLastProcessedEvent)
        XCTAssertNotNil(sessionReplayProcessor.storedLastSentEvent)
    }

    func testBackgroundProcessing() throws {
        let event = try SessionReplayTestBuilder.buildDataEvent()
        let requestExpectation = XCTestExpectation(description: "Send request")

        let eventManager = try XCTUnwrap(agent?.eventManager as? DefaultEventManager)
        let sessionReplayProcessor = eventManager.sessionReplayProcessor

        sessionReplayProcessor.sendEvent(
            event,
            completion: { success in
                XCTAssert(success)

                requestExpectation.fulfill()
            }
        )

        XCTAssertNotNil(sessionReplayProcessor.storedLastProcessedEvent)
        wait(for: [requestExpectation], timeout: 10)
        XCTAssertTrue((sessionReplayProcessor.storedLastSentEvent as? SessionReplayDataEvent) === event)
    }


    // MARK: - Helpers

    private func publishReplayMetadata(through eventManager: DefaultEventManager, sessionStart: Date) throws -> [String: Any] {
        let startMs = Int(sessionStart.timeIntervalSince1970 * 1_000) + 10
        let metadata = Metadata(startUnixMs: startMs, endUnixMs: startMs + 1)
        let published = expectation(description: "Publish replay data")

        eventManager.publish(data: Data([0]), metadata: metadata) { success in
            XCTAssertTrue(success)
            published.fulfill()
        }

        wait(for: [published], timeout: 10)

        let event = try XCTUnwrap(eventManager.sessionReplayProcessor.storedLastProcessedEvent)
        let metadataValue = try XCTUnwrap(event.attributes?["segmentMetadata"])
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(metadataValue.description.utf8)) as? [String: Any])
    }

    private func checkEventAttributes(_ event: SplunkCommon.AgentEvent) throws {
        let eventAttributes = try XCTUnwrap(event.attributes)

        // Metadata
        let metadataValue = eventAttributes["segmentMetadata"]
        let metadataData = try XCTUnwrap(metadataValue?.description.data(using: .utf8))
        let metadata = try JSONDecoder().decode(CiscoSessionReplay.Metadata.self, from: metadataData)
        XCTAssertNotNil(metadataValue)
        XCTAssertNotNil(metadata)

        // Script ID
        let scriptID = eventAttributes["splunk.scriptInstance"]
        XCTAssertNotNil(scriptID)

        // Experimental attributes for integration PoC
        let totalChunks = eventAttributes["rr-web.total-chunks"]
        XCTAssertEqual(totalChunks, .double(1))

        let chunk = eventAttributes["rr-web.chunk"]
        XCTAssertEqual(chunk, .double(1))

        let eventNumber = eventAttributes["rr-web.event"]
        XCTAssertEqual(eventNumber, .int(1))

        let offset = eventAttributes["rr-web.offset"]
        XCTAssertEqual(offset, .double(1))
    }

    private func checkEventProperties(_ event: SplunkCommon.AgentEvent) throws {
        XCTAssertNotNil(event.domain)
        XCTAssertNotNil(event.name)
        XCTAssertNotNil(event.instrumentationScope)
        XCTAssertNotNil(event.component)

        XCTAssertNotNil(event.sessionId)
        XCTAssertNotNil(event.timestamp)
    }
}
