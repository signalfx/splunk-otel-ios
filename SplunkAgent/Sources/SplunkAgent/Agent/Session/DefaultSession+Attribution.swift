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

extension DefaultSession {

    // MARK: - Historical attribution

    /// Returns the newest session whose interval covers the timestamp.
    ///
    /// Callers must hold the access queue. Backs the public `sessionId(for:)`; spans get their session
    /// at start instead.
    func sessionLocked(for timestamp: Date) -> SessionItem? {
        // A time that is not finite belongs to no session. Checked here because a NaN time passes the
        // comparisons below in apps built with SDKs before iOS 27.2, whose `Date` takes `<=` and `>=`
        // from `Comparable`: `!(rhs < lhs)`, which is `true` for NaN.
        guard timestamp.timeIntervalSinceReferenceDate.isFinite else {
            return nil
        }

        // Read once: each lookup scans the whole stored history, and `maxSessionLength` reads the
        // configuration.
        let tolerance = Self.deadlineTolerance
        let maximumLength = maxSessionLength
        let terminatingSessionId = isTerminating ? currentSession?.id : nil
        let sessions = sessionsModel.sessions
        let sortedStarts = sessions.map(\.start).sorted()
        var newestCovering: SessionItem?

        for session in sessions {
            let end = effectiveEnd(
                of: session,
                tolerance: tolerance,
                maximumLength: maximumLength,
                terminatingSessionId: terminatingSessionId,
                nextStart: session.end == nil ? sortedStarts.first { $0 > session.start } : nil
            )

            guard timestamp >= session.start,
                timestamp <= end,
                newestCovering.map({ session.start > $0.start }) ?? true
            else {
                continue
            }

            newestCovering = session
        }

        return newestCovering
    }

    /// The last timestamp a session can legitimately own.
    ///
    /// A record with no end, such as one that an earlier agent version closed without storing its end,
    /// is bounded by the maximum length, as earlier versions bounded every record, and by the start of the
    /// next session: sessions do not overlap, so a time after a newer session ended is in a gap, not in
    /// the older session.
    ///
    /// The tolerance applies only to the maximum-length bound, because the rotation at that boundary
    /// runs from a deadline call on the main queue that can start slightly late. An explicit end is
    /// an exact moment and must not be widened by it. A rotation later than the tolerance leaves the
    /// timestamps between this end and the rotation without a session (see ``deadlineTolerance``).
    ///
    /// While the app is terminating, the session still current after the termination close is
    /// bounded only by its maximum length, so telemetry from `willTerminateNotification` observers
    /// that run after the agent's keeps that session. At the next launch its stored end bounds it.
    ///
    /// - Parameters:
    ///   - session: The stored record.
    ///   - tolerance: The late-deadline tolerance for the maximum-length bound.
    ///   - maximumLength: The maximum session length, read once by the caller.
    ///   - terminatingSessionId: The ID of the current session while the app is terminating, else `nil`.
    ///   - nextStart: The earliest start of a stored session that started after this one, or `nil`.
    /// - Returns: The last timestamp the session can own.
    func effectiveEnd(
        of session: SessionItem,
        tolerance: TimeInterval,
        maximumLength: TimeInterval,
        terminatingSessionId: String?,
        nextStart: Date?
    ) -> Date {
        let maximumEnd = session.start + maximumLength + tolerance

        if session.id == terminatingSessionId {
            return maximumEnd
        }

        if let end = session.end {
            return min(end, maximumEnd)
        }

        return nextStart.map { min($0, maximumEnd) } ?? maximumEnd
    }


    // MARK: - Expiry checks

    /// Whether the current session has been backgrounded past its grace period.
    ///
    /// Callers must hold the access queue.
    func isInBackgroundTooLongLocked(at timestamp: Date) -> Bool {
        guard let enterBackground else {
            return false
        }

        return timestamp.timeIntervalSince(enterBackground) > sessionTimeout
    }

    /// Whether the current session has exceeded the maximum session length.
    ///
    /// Callers must hold the access queue.
    func isSessionTooLongLocked(at timestamp: Date) -> Bool {
        guard let currentSession else {
            return false
        }

        return timestamp.timeIntervalSince(currentSession.start) > maxSessionLength
    }


    // MARK: - Sessions identification

    func sessionId(for timestamp: Date) -> String? {
        synchronized {
            sessionLocked(for: timestamp)?.id
        }
    }
}
