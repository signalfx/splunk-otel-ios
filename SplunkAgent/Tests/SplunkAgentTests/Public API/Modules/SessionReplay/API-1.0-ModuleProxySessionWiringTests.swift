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
import SplunkCommon
import SplunkSessionReplayProxy
import XCTest

@testable import SplunkAgent

/// The Session Replay proxy that the agent installs asks the agent whether a session exists.
final class SessionReplayProxyWiringTests: XCTestCase {

    // MARK: - Tests

    func testInstalledProxyFollowsTheAgentSession() throws {
        // A foreground-aware session for an active app, so the test does not depend on the agent's mode.
        let session = DefaultSession(applicationActivity: { .active }, scheduleDeadline: { _, _ in nil })
        let agent = try AgentTestBuilder.build(with: ConfigurationTestBuilder.buildDefault(), session: session)

        let moduleConfigurations: [Any] = [SessionReplayConfiguration(enabled: true, samplingRate: 1.0)]
        agent.moduleConfigurations = moduleConfigurations
        agent.modulesManager = DefaultModulesManager(
            rawConfiguration: nil,
            moduleConfigurations: moduleConfigurations,
            for: SessionReplayOnlyModulesPool.self
        )
        agent.customizeModules()

        let proxy = try XCTUnwrap(agent.sessionReplayProxy as? SplunkAgent.SessionReplay)
        XCTAssertNotNil(session.currentSessionId)
        XCTAssertTrue(proxy.hasCurrentSession())

        session.endSession()
        XCTAssertNil(session.currentSessionId)
        XCTAssertFalse(proxy.hasCurrentSession(), "The proxy reports a session after the agent's session ended.")

        session.createSessionForActivationIfNeeded()
        XCTAssertNotNil(session.currentSessionId)
        XCTAssertTrue(proxy.hasCurrentSession())
    }
}


// MARK: - Test Support

/// A pool with only the Session Replay module, so the agent installs nothing else.
private final class SessionReplayOnlyModulesPool: AgentModulesPool {
    static var `default`: [any Module.Type] {
        [CiscoSessionReplay.SessionReplay.self]
    }
}
