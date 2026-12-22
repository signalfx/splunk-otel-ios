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

/// A session object is a representation of the current user session.
public final class Session {

    // MARK: - Internal

    private unowned let owner: SplunkRum


    // MARK: - State

    /// An object that reflects the current session's state, a ``SessionState`` instance.
    public private(set) lazy var state = SessionState(for: owner)


    // MARK: - Initialization

    init(for owner: SplunkRum) {
        self.owner = owner
    }
}


extension Session {

    // MARK: - Metadata

    /// Session metadata serialized as a Base64-encoded JSON string.
    ///
    /// The returned value can be used to transfer a session from one agent to another.
    /// The format is opaque to the hosting application.
    ///
    /// Returns `nil` when there is no current session or if the metadata cannot be serialized.
    public var metadata: String? {
        guard let snapshot = owner.currentSession.currentSessionSnapshot else {
            return nil
        }

        let user = owner.currentUser

        let anonymousUserId: String?

        if user.trackingMode != .noTracking {
            anonymousUserId = user.userIdentifier
        }
        else {
            anonymousUserId = nil
        }

        let sessionMetadata = SessionMetadata(
            sessionId: snapshot.session.id,
            anonymousUserId: anonymousUserId,
            sessionStart: Int64(snapshot.session.start.timeIntervalSince1970 * 1_000),
            sessionLastActivity: Int64(snapshot.lastActivity.timeIntervalSince1970 * 1_000)
        )

        do {
            let jsonData = try JSONEncoder().encode(sessionMetadata)
            return jsonData.base64EncodedString()
        }
        catch {
            owner.logger.log(level: .error, isPrivate: false) {
                "Failed to serialize session metadata: \(error)"
            }
            return nil
        }
    }
}


extension Session {

    // MARK: - Notifications

    /// Posted just before the current session closes.
    ///
    /// The notification `object` is a `String` containing the ID of the closing session.
    /// There is no `userInfo` dictionary.
    ///
    /// This notification is posted once for each session that expires or rotates: at the maximum session
    /// length, or after the app has stayed in the background for longer than the session timeout.
    /// It is posted while the closing session is still current, so ``SessionState/id`` still returns
    /// the closing ID inside an observer. ``sessionDidResetNotification`` follows when the new session
    /// is current or the expiry has left the agent without a session.
    ///
    /// It is **not** posted when the first session of a process is created or when the app terminates.
    ///
    /// It is posted on the thread that notices the change, normally the main thread. If your observer
    /// must run on the main thread, register it with `queue: .main`. As ``sessionDidResetNotification``
    /// is always posted on the main thread, a will-reset posted on another thread can arrive before
    /// the did-reset of the previous change.
    ///
    /// ```swift
    /// NotificationCenter.default.addObserver(
    ///     forName: Session.sessionWillResetNotification,
    ///     object: nil,
    ///     queue: .main
    /// ) { notification in
    ///     let closingSessionId = notification.object as? String
    /// }
    /// ```
    public static let sessionWillResetNotification = DefaultSession.sessionWillResetNotification

    /// Posted after the current session changes, including when the first session of a process is created.
    ///
    /// The notification `object` is a `String` containing the new current session ID, or `nil` for an
    /// expiry without a replacement in foreground-aware mode. When the
    /// change has a previous session ID, as listed below, the `userInfo` dictionary contains it, a
    /// `String`, under ``previousSessionIdUserInfoKey``. Otherwise there is no `userInfo` dictionary.
    ///
    /// This notification is posted once for each change:
    ///
    /// - The first session of a process is created during
    ///   ``SplunkRum/install(with:moduleConfigurations:)`` in compatibility mode, or when the app
    ///   becomes active in foreground-aware mode. There is no previous session ID.
    /// - A session expires without a replacement in foreground-aware mode: the previous session ID
    ///   is the ID of the ended session and no new session start is posted.
    /// - A session is rotated at the maximum session length: the previous session ID is the ID of
    ///   the rotated session, the value that the new session's `session.start` event carries in
    ///   `session.previous_id` when it is sent.
    /// - A session is rotated after the app has stayed in the background for longer than the session
    ///   timeout: there is no previous session ID.
    ///
    /// A rotation is preceded by ``sessionWillResetNotification``. This notification is **not** posted
    /// when the app terminates, and nothing is posted when the agent does not run: when it is sampled
    /// out, on an unsupported platform, or when `install` throws.
    ///
    /// A missing `userInfo` does not mean that a process started: the rotation after the background
    /// timeout has none either. An observer registered before `install` receives the first session's
    /// notification as its first did-reset notification.
    ///
    /// It is posted on the main thread, in the order of the changes. The first session's notification
    /// is posted after ``SplunkRum/shared`` has been set to the installed agent, so an observer can read
    /// the agent from it. When `install` is called on the main thread, the notification is posted
    /// before `install` returns. When it is called off the main thread, the notification is posted
    /// later on the main queue, and can arrive after that call returns. To receive the first session's
    /// notification, register your observer before you install the agent. To be sure your observer
    /// runs on the main thread, register it with `queue: .main`.
    ///
    /// ```swift
    /// NotificationCenter.default.addObserver(
    ///     forName: Session.sessionDidResetNotification,
    ///     object: nil,
    ///     queue: .main
    /// ) { notification in
    ///     let newSessionId = notification.object as? String
    ///     let previousSessionId = notification.userInfo?[Session.previousSessionIdUserInfoKey] as? String
    /// }
    /// ```
    public static let sessionDidResetNotification = DefaultSession.sessionDidResetNotification

    /// The `userInfo` key under which ``sessionDidResetNotification`` carries the previous session ID.
    ///
    /// The key is `"previousSessionId"` and its value is a `String`.
    /// A linked rotation uses the value carried in the new `session.start` event's `session.previous_id`.
    /// An expiry without a replacement uses the ended session's ID.
    public static let previousSessionIdUserInfoKey = DefaultSession.previousSessionIdUserInfoKey
}


extension Session {

    // MARK: - Identifier

    /// Identification of recorded session in given time.
    ///
    /// Some events can be tracked with a delay caused by, e.g., its asynchronous pre-processing
    /// or an application crash.
    ///
    /// This method returns the respective session ID for the timestamp the event originates.
    ///
    /// - Parameter timestamp: The timestamp for which the session identifier is requested.
    ///
    /// - Returns: The corresponding `sessionId` or `nil` if the session did not exist at that time.
    public func sessionId(for timestamp: Date) -> String? {
        owner.currentSession.sessionId(for: timestamp)
    }
}
