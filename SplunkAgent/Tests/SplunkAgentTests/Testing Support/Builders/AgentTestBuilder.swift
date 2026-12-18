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

import CiscoLogger

@testable import SplunkAgent

final class AgentTestBuilder {

    // MARK: - Basic builds

    static func buildDefault() throws -> SplunkRum {
        // We use prepared configuration
        let configuration = try ConfigurationTestBuilder.buildDefault()

        // Agent configured for tests
        return try build(with: configuration)
    }

    /// Builds an agent for tests and activates its session.
    ///
    /// The default session sees an active app, whatever the state of the test host, so on the main
    /// thread it exists when this method returns.
    static func build(
        with configuration: AgentConfiguration,
        session: AgentSession = DefaultSession(
            applicationActivity: { .active },
            scheduleDeadline: { _, _ in nil }
        ),
        user: AgentUser = DefaultUser(),
        sessionSampler: AgentSessionSampler = SamplerFactory.alwaysOnSampler()
    ) throws -> SplunkRum {
        // Custom key-value storage instance with different keys for testing
        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: "com.splunk.rum.test.")
        // A client that sends no request, so the agent never fetches the remote configuration
        let apiClient = NoRequestAPIClient()

        let handler = ConfigurationHandler(
            for: configuration,
            apiClient: apiClient,
            storage: storage
        )

        let appStateModel = AppStateModel(storage: storage)
        let appStateManager = AppStateManager(appStateModel: appStateModel)

        // Agent configured for tests
        let agent = SplunkRum(
            configurationHandler: handler,
            user: user,
            session: session,
            appStateManager: appStateManager,
            sessionSampler: sessionSampler
        )

        // Links the current session with the agent
        (agent.currentSession as? DefaultSession)?.attachOwner(agent)
        (agent.currentSession as? DefaultSession)?.activate()

        // Each agent adds a log processor to the shared log pool, and every processor prints every
        // line, so test agents that outlive their tests would multiply the log output of later tests
        _ = agent.logProcessor.verbosity(.silent)

        return agent
    }
}
