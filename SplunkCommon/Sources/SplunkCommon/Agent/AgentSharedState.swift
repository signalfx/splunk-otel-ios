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

import Foundation

/// Internal protocol for sharing agent state with modules.
///
/// The Agent uses the protocol internally to manage Modules and their Events.
public protocol AgentSharedState: AnyObject, Sendable {

    // MARK: - General state

    /// Identification of the current session, or an empty string when there is no session.
    var sessionId: String { get }

    /// Session metadata serialized as a Base64-encoded JSON string.
    ///
    /// The returned value can be used to transfer a session from one agent to another.
    /// Returns `nil` when there is no current session or if the metadata cannot be serialized.
    var sessionMetadata: String? { get }

    /// Agent version.
    var agentVersion: String { get }

    /// Returns application state for the given timestamp.
    func applicationState(for timestamp: Date) -> String?
}

extension AgentSharedState {

    /// Default implementation returns `nil`; conformers may override to provide metadata.
    public var sessionMetadata: String? {
        nil
    }
}


extension AgentSharedState {

    /// The current session ID, or `nil` when there is no session.
    ///
    /// Reads ``sessionId`` once, so a session change between two reads cannot mix their values.
    @_spi(SplunkInternal)
    public var currentSessionId: String? {
        let id = sessionId

        return id.isEmpty ? nil : id
    }
}
