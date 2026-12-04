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

/// This struct implements a non operational variant of the AgentSession.
///
/// Used before installation, on unsupported platforms, and after the agent samples itself out;
/// every accessor reports no session.
struct NoOpSession: AgentSession {
    let currentSessionItem: SessionItem? = nil
    let didReadStoredSessions = false

    var currentSessionId: String? {
        nil
    }

    func sessionId(for _: Date) -> String? {
        nil
    }

    var currentSessionStart: Date? {
        nil
    }

    var currentSessionLastActivity: Date? {
        nil
    }

    var currentSessionSnapshot: SessionSnapshot? {
        nil
    }

    func trackActivity(at _: Date) {}

    func trackAcceptedTelemetry(forSessionId _: String) {}
}
