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

// MARK: - Mock shared state

/// Tests own and mutate this state on the thread that reads it.
///
/// Off-main refreshes publish on main.
/// A lock around the stored values would allow the fixture to be used concurrently.
final class MockAgentSharedState: AgentSharedState, @unchecked Sendable {
    var sessionId: String = "mock-session-id"
    var sessionMetadata: String?
    var agentVersion: String = "1.0.0"

    func applicationState(for _: Date) -> String? {
        "foreground"
    }
}
