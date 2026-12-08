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
import SplunkAgent

/// A state object that reflects the current session's state.
///
/// The agent can have no session, for example before installation or when it is sampled out. Then
/// `sessionID` is `nil`, and `start` and `lastActivity` are 0.
///
/// - Warning: Check `sessionID` for `nil` before you put it in a collection. A `nil` value in a
///   literal such as `@{@"rumSessionId": state.sessionID}` raises `NSInvalidArgumentException`.
///
/// ```objc
/// NSString *sessionID = agent.session.state.sessionID;
/// if (sessionID != nil) {
///     attributes[@"rumSessionId"] = sessionID;
/// }
/// ```
@objc(SPLKSessionState)
public final class SessionStateObjC: NSObject {

    // MARK: - Internal

    private unowned let owner: SplunkRumObjC


    // MARK: - Public API

    /// Identification of recorded session.
    ///
    /// Returns `nil` while the agent has no current session.
    @objc(sessionID)
    public var id: String? {
        owner.agent.session.state.id
    }

    /// Session start timestamp in Unix milliseconds.
    ///
    /// Returns zero while the agent has no current session. Check `sessionID` first.
    @objc
    public var start: Int64 {
        owner.agent.session.state.start ?? 0
    }

    /// Last recorded session activity timestamp in Unix milliseconds.
    ///
    /// Falls back to ``start`` if no activity has been tracked yet in this session.
    /// Returns zero while the agent has no current session. Check `sessionID` first.
    @objc
    public var lastActivity: Int64 {
        owner.agent.session.state.lastActivity ?? 0
    }

    /// Value of the currently used session sampling rate.
    @objc
    public var samplingRate: Double {
        owner.agent.session.state.samplingRate
    }


    // MARK: - Initialization

    init(for owner: SplunkRumObjC) {
        self.owner = owner
    }
}
