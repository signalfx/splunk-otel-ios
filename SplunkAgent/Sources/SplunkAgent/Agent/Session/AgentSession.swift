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
internal import SplunkCommon

/// Defines the basic properties and behavior of the session manager.
protocol AgentSession: ActivityTracker {

    // MARK: - Identification

    /// Session identifier.
    var currentSessionId: String? { get }

    /// Session item object holding session metadata.
    var currentSessionItem: SessionItem? { get }

    /// Session identifier history.
    func sessionId(for timestamp: Date) -> String?

    /// Session history at the precision supplied by Session Replay.
    func sessionId(overlapping bucket: Range<Date>) -> String?

    /// The timestamp when the current session was created.
    var currentSessionStart: Date? { get }


    // MARK: - Session activity

    /// The latest tracked activity timestamp for the current session.
    ///
    /// Falls back to ``currentSessionStart`` if no activity has been tracked yet.
    var currentSessionLastActivity: Date? { get }

    /// The current session and its last activity, read together, or `nil` with no session.
    var currentSessionSnapshot: SessionSnapshot? { get }

    /// Records a telemetry activity event for the current session.
    ///
    /// - Parameter date: The timestamp of the activity.
    func trackActivity(at date: Date)

    /// Reports that telemetry of a session is accepted for export.
    ///
    /// A session start event held back for that session is sent in response.
    /// Safe to call from any thread; the event is sent asynchronously.
    ///
    /// - Parameter sessionId: The identifier of the session the telemetry belongs to.
    func trackAcceptedTelemetry(forSessionId sessionId: String)


    // MARK: - Session change notifications

    /// A notification that posts before the current session will be changed.
    ///
    /// The `object` of the notification is a string with the ID of the closed session.
    /// There is no `userInfo` dictionary.
    static var sessionWillResetNotification: Notification.Name { get }

    /// A notification that posts on the main thread after the current session did change, including
    /// when the first session of a process is created.
    ///
    /// The `object` of the notification is a string with the ID of the new session, or `nil` if the
    /// session ended without a replacement. When the change has a previous session ID, the `userInfo`
    /// dictionary holds it under ``previousSessionIdUserInfoKey``; otherwise there is no `userInfo` dictionary.
    static var sessionDidResetNotification: Notification.Name { get }
}


/// The current session and its last activity, read at the same moment.
struct SessionSnapshot: Equatable {

    /// The current session.
    let session: SessionItem

    /// The latest tracked activity of the session, or its start if none has been tracked yet.
    let lastActivity: Date
}


extension AgentSession {

    // MARK: - Session history

    func sessionId(overlapping bucket: Range<Date>) -> String? {
        guard !bucket.isEmpty else {
            return nil
        }

        let lastInstant = Date(timeIntervalSinceReferenceDate: bucket.upperBound.timeIntervalSinceReferenceDate.nextDown)
        return sessionId(for: lastInstant) ?? sessionId(for: bucket.lowerBound)
    }


    // MARK: - Session change notifications

    static var sessionWillResetNotification: Notification.Name {
        Notification.Name(
            PackageIdentifier.default(named: "session-will-reset")
        )
    }

    static var sessionDidResetNotification: Notification.Name {
        Notification.Name(
            PackageIdentifier.default(named: "session-did-reset")
        )
    }

    /// The `userInfo` key under which ``sessionDidResetNotification`` carries the previous session ID.
    ///
    /// The value is the `session.previous_id` that the new session's `session.start` event carries
    /// when it is sent.
    static var previousSessionIdUserInfoKey: String {
        "previousSessionId"
    }
}
