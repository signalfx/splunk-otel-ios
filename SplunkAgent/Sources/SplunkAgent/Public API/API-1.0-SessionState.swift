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

/// A state object that reflects the current session's state.
///
/// The agent can have no session before installation, when it is sampled out, or while
/// foreground-aware mode is waiting to start a session. Then ``SessionState/id``,
/// ``SessionState/start`` and ``SessionState/lastActivity`` are `nil`.
/// These properties are optional in compatibility mode too. Unwrap the values your code uses:
///
/// ```swift
/// if let sessionId = SplunkRum.shared.session.state.id {
///     print("Current session: \(sessionId)")
/// }
/// ```
public final class SessionState {

    // MARK: - Internal

    private unowned let owner: SplunkRum


    // MARK: - Initialization

    init(for owner: SplunkRum) {
        self.owner = owner
    }
}

extension SessionState {

    // MARK: - Public properties

    /// Identification of recorded session.
    ///
    /// Returns `nil` while the agent has no current session.
    public var id: String? {
        owner.currentSession.currentSessionId
    }

    /// Session start timestamp in Unix milliseconds.
    ///
    /// Returns `nil` while the agent has no current session.
    public var start: Int64? {
        guard let start = owner.currentSession.currentSessionStart else {
            return nil
        }

        return Int64(start.timeIntervalSince1970 * 1_000)
    }

    /// Last recorded session activity timestamp in Unix milliseconds.
    ///
    /// Falls back to ``start`` if no activity has been tracked yet in this session.
    /// Returns `nil` while the agent has no current session.
    public var lastActivity: Int64? {
        guard let lastActivity = owner.currentSession.currentSessionLastActivity else {
            return nil
        }

        return Int64(lastActivity.timeIntervalSince1970 * 1_000)
    }

    /// Value of the currently used session sampling rate.
    public var samplingRate: Double {
        owner.agentConfiguration.session.samplingRate
    }
}
