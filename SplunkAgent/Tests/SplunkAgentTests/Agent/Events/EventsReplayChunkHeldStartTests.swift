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
import OpenTelemetryApi
import XCTest

@testable import SplunkAgent

/// A Session Replay chunk releases the held `session.start` of the session that covers it.
final class EventsReplayChunkHeldStartTests: XCTestCase {

    // MARK: - Tests

    /// A chunk spanning a rotation is sent under the session that covered its start and releases that session's held start.
    func testReplayChunkSpanningRotationUsesSessionAtStart() throws {
        let coveringSessionId = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        let currentSessionId = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        let boundary = Date().addingTimeInterval(-30)

        // Building the event manager registers its tracer provider globally.
        let originalTracerProvider = OpenTelemetry.instance.tracerProvider
        addTeardownBlock {
            OpenTelemetry.registerTracerProvider(tracerProvider: originalTracerProvider)
        }

        // The chunk starts in the session that ended at the boundary and is published after a rotation.
        let configuration = try ConfigurationTestBuilder.buildDefault()
        let session = CoveringAgentSession(
            currentSessionId: currentSessionId,
            boundary: boundary,
            sessionIdBeforeBoundary: coveringSessionId
        )
        let rotatedAgent = try AgentTestBuilder.build(with: configuration, session: session)
        let modulesManager = DefaultModulesManager(
            rawConfiguration: nil,
            moduleConfigurations: nil,
            for: ReplayChunkTestModulesPool.self
        )
        rotatedAgent.modulesManager = modulesManager
        rotatedAgent.eventManager = try DefaultEventManager(with: configuration, agent: rotatedAgent)
        rotatedAgent.registerModulePublish()

        // Spans that other tests' agents build on the global provider must not reach this pipeline: they
        // would release their own session IDs here. Replay data releases its start without the provider.
        OpenTelemetry.registerTracerProvider(tracerProvider: originalTracerProvider)

        let module = try XCTUnwrap(
            modulesManager.module(ofType: ReplayChunkTestModule.self)
        )
        let eventManager = try XCTUnwrap(
            rotatedAgent.eventManager as? DefaultEventManager
        )
        let startUnixMs = Int(boundary.addingTimeInterval(-8).timeIntervalSince1970 * 1_000)
        let metadata = CiscoSessionReplay.Metadata(startUnixMs: startUnixMs, endUnixMs: startUnixMs + 15_000)
        let chunkEnd = Date(timeIntervalSince1970: Double(metadata.endUnixMs) / 1_000)
        XCTAssertEqual(session.sessionId(for: metadata.timestamp), coveringSessionId)
        XCTAssertEqual(session.sessionId(for: chunkEnd), currentSessionId)

        // In-memory stand-ins for the persistent index and the recording-event memory
        eventManager.sessionReplayIndexer = InMemoryEventIndexer()
        eventManager.sessionReplayMemorizer = UnavailableEventMemorizer()

        let processed = expectation(
            for: NSPredicate { _, _ in
                eventManager.sessionReplayProcessor.storedLastProcessedEvent != nil
            },
            evaluatedWith: eventManager
        )

        module.publish(metadata: metadata, data: Data([0x01]))
        wait(for: [processed], timeout: 5)

        let dataEvent = try XCTUnwrap(eventManager.sessionReplayProcessor.storedLastProcessedEvent as? SessionReplayDataEvent)
        XCTAssertEqual(dataEvent.sessionId, coveringSessionId)

        // The chunk releases the held start of the session that covers it, not of the current one.
        XCTAssertEqual(session.trackedSessionIds.value, [coveringSessionId])
    }
}
