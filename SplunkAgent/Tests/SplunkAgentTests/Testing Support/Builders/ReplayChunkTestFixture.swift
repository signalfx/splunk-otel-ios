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

import SplunkSessionReplayProxy
import XCTest

@testable import SplunkAgent


/// An agent wired to a Session Replay stand-in through its real publish path.
struct ReplayChunkTestFixture {
    /// Holds the agent for the test, as the event manager keeps only an unowned reference to it.
    let agent: SplunkRum
    let model: SessionsModel
    let session: DefaultSession
    let module: ReplayChunkTestModule
    let eventManager: DefaultEventManager


    // MARK: - Building

    /// Builds an agent with the supplied session history.
    static func build(sessionsModel: SessionsModel, in testCase: XCTestCase) throws -> Self {
        // Building the event manager registers its tracer provider globally
        testCase.restoreOpenTelemetryGlobalsAtTeardown()

        // As at a launch with the default `allowBackgroundSessionCreation` (`true`): activation creates the session
        let session = DefaultSession(
            sessionsModel: sessionsModel,
            allowBackgroundSessionCreation: true,
            applicationActivity: { .active },
            scheduleDeadline: { _, _ in nil }
        )
        let configuration = try ConfigurationTestBuilder.buildDefault()
        let agent = try AgentTestBuilder.build(with: configuration, session: session)
        testCase.stopAtTeardown(agent)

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

        return Self(agent: agent, model: sessionsModel, session: session, module: module, eventManager: eventManager)
    }
}
