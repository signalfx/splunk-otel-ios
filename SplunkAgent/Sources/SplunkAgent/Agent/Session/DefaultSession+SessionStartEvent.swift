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

extension DefaultSession {

    // MARK: - Session start event

    /// A session start event that is held until its session produces telemetry.
    struct PendingSessionStart {
        let session: SessionItem
        let previousSessionId: String?
        let screenName: String?

        var event: SessionStartEvent {
            SessionStartEvent(
                timestamp: session.start,
                sessionId: session.id,
                previousSessionId: previousSessionId,
                screenName: screenName
            )
        }
    }

    /// The most start events held at once: the current session and the two sessions it replaced.
    ///
    /// Held starts are small and sessions rotate rarely (every 4 hours by default), so keeping the
    /// two latest replaced sessions covers buffered or long-running telemetry of those sessions.
    /// When the limit is exceeded, the oldest start is dropped.
    /// A session that ended without a replacement keeps its held start in the same way, so its late telemetry can still release it.
    static let maxHeldSessionStarts = 3

    /// Returns the new held starts, dropping the oldest beyond ``maxHeldSessionStarts``.
    func pendingSessionStarts(afterHolding pending: PendingSessionStart) -> [PendingSessionStart] {
        var starts = pendingSessionStarts.filter { $0.session.id != pending.session.id }
        starts.append(pending)
        return Array(starts.suffix(Self.maxHeldSessionStarts))
    }
}
