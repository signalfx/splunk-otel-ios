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

import CiscoDiskStorage
import CiscoEncryption
import CiscoSessionReplay
import Foundation
import XCTest

@testable import SplunkAgent

/// A Session Replay chunk releases the held `session.start` of the session that covers it.
final class EventsReplayChunkHeldStartTests: XCTestCase {

    // MARK: - Tests

    /// A chunk spanning a rotation is sent under the session that covered its start and releases that session's held start.
    func testSpanningChunkUsesStartingSession() throws {
        let coveringSessionId = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        let currentSessionId = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        let boundary = Date().addingTimeInterval(-30)

        // The chunk starts in the session that ended at the boundary and is published after a rotation.
        let configuration = ConfigurationTestBuilder.buildDefaultWithoutEndpoint()
        let session = CoveringAgentSession(
            currentSessionId: currentSessionId,
            boundary: boundary,
            sessionIdBeforeBoundary: coveringSessionId
        )
        let rotatedAgent = try AgentTestBuilder.build(with: configuration, session: session)
        stopAtTeardown(rotatedAgent)
        let modulesManager = DefaultModulesManager(
            rawConfiguration: nil,
            moduleConfigurations: nil,
            for: ReplayChunkTestModulesPool.self
        )
        rotatedAgent.modulesManager = modulesManager
        let replayDiskStorage = Self.makeReplayDiskStorage()
        defer { try? replayDiskStorage.delete(forKey: KeyBuilder("")) }
        let eventManager = try makeLocalEventManager(configuration: configuration, agent: rotatedAgent, replayDiskStorage: replayDiskStorage)
        rotatedAgent.eventManager = eventManager
        rotatedAgent.registerModulePublish()

        let module = try XCTUnwrap(
            modulesManager.module(ofType: ReplayChunkTestModule.self)
        )
        let startUnixMs = Int(boundary.addingTimeInterval(-8).timeIntervalSince1970 * 1_000)
        let metadata = CiscoSessionReplay.Metadata(startUnixMs: startUnixMs, endUnixMs: startUnixMs + 15_000)
        let chunkEnd = Date(timeIntervalSince1970: Double(metadata.endUnixMs) / 1_000)
        XCTAssertEqual(session.sessionId(for: metadata.timestamp), coveringSessionId)
        XCTAssertEqual(session.sessionId(for: chunkEnd), currentSessionId)

        // In-memory stand-ins for the persistent index and the recording-event memory
        eventManager.sessionReplayIndexer = InMemoryEventIndexer()
        eventManager.sessionReplayMemorizer = UnavailableEventMemorizer()

        let deleted = expectation(description: "The module receives the deletion request for the processed chunk.")
        module.onDelete = { deletedMetadata in
            if deletedMetadata == metadata {
                deleted.fulfill()
            }
        }
        defer { module.onDelete = nil }

        module.publish(metadata: metadata, data: Data([0x01]))
        guard XCTWaiter.wait(for: [deleted], timeout: 5) == .completed else {
            XCTFail("The Replay chunk did not finish processing.")
            return
        }

        let dataEvent = try XCTUnwrap(eventManager.sessionReplayProcessor.storedLastProcessedEvent as? SessionReplayDataEvent)
        XCTAssertEqual(dataEvent.sessionId, coveringSessionId)
        let pendingReplayKey = KeyBuilder("pendingUploadFiles").append("replay")
        XCTAssertEqual(try replayDiskStorage.list(forKey: pendingReplayKey).count, 1, "Expected one privately stored chunk.")

        // The chunk releases the held start of the session that covers it, not of the current one.
        XCTAssertEqual(session.trackedSessionIds.value, [coveringSessionId])
    }


    // MARK: - Private methods

    private static func makeReplayDiskStorage() -> FilesystemDiskStorage {
        FilesystemDiskStorage(
            prefix: FilesystemPrefix(module: "EventsReplayChunkHeldStartTests", instance: UUID().uuidString),
            rules: .default,
            encryption: NoneEncryption()
        )
    }

    private func makeLocalEventManager(
        configuration: AgentConfiguration,
        agent: SplunkRum,
        replayDiskStorage: FilesystemDiskStorage
    ) throws -> DefaultEventManager {
        let globalProviders = OpenTelemetryGlobals()
        let eventManager = try DefaultEventManager(
            with: configuration,
            agent: agent,
            registerProvidersGlobally: false,
            replayDiskStorage: replayDiskStorage
        )
        let providersAfterSetup = OpenTelemetryGlobals()

        XCTAssertTrue(
            (providersAfterSetup.tracerProvider as AnyObject) === (globalProviders.tracerProvider as AnyObject),
            "The local pipeline replaced the global tracer provider."
        )
        XCTAssertTrue(
            (providersAfterSetup.loggerProvider as AnyObject) === (globalProviders.loggerProvider as AnyObject),
            "The local pipeline replaced the global logger provider."
        )

        return eventManager
    }
}
