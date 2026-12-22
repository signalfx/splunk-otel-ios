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

@testable import SplunkAgent

/// Records the session's will-reset and did-reset notifications posted on a notification center,
/// `NotificationCenter.default` unless a test gives another one.
///
/// Agents left running by other tests post on the default center, so a test reads only the posts
/// that name its own sessions, with ``posts(naming:)``. The observers run on the posting thread.
final class SessionResetRecorder {

    // MARK: - Recorded post

    /// One recorded notification.
    struct Post: Equatable {

        /// The notification's name: the will-reset or the did-reset notification.
        let name: Notification.Name

        /// The notification's `object`.
        let sessionId: String?

        /// The previous session ID in the notification's `userInfo`.
        let previousSessionId: String?

        /// Whether the notification has a `userInfo` dictionary.
        let hasUserInfo: Bool

        /// Whether the notification was posted on the main thread.
        let isMainThread: Bool

        /// A will-reset post for the closing session, by default on the main thread.
        static func willReset(_ sessionId: String, isMainThread: Bool = true) -> Self {
            Self(
                name: DefaultSession.sessionWillResetNotification,
                sessionId: sessionId,
                previousSessionId: nil,
                hasUserInfo: false,
                isMainThread: isMainThread
            )
        }

        /// A did-reset post on the main thread, with `userInfo` only when there is a previous session ID.
        static func didReset(_ sessionId: String, previous previousSessionId: String? = nil) -> Self {
            Self(
                name: DefaultSession.sessionDidResetNotification,
                sessionId: sessionId,
                previousSessionId: previousSessionId,
                hasUserInfo: previousSessionId != nil,
                isMainThread: true
            )
        }
    }


    // MARK: - Private

    private let lock = NSLock()
    private var recorded: [Post] = []
    private var observers: [NSObjectProtocol] = []
    private let notificationCenter: NotificationCenter
    private let didResetHandler: ((Notification) -> Void)?


    // MARK: - Initialization

    /// Starts recording.
    ///
    /// - Parameters:
    ///   - notificationCenter: The center to record. The agent's session posts on `.default`.
    ///   - didResetHandler: Called with each did-reset notification after it is recorded,
    ///     on the posting thread.
    init(notificationCenter: NotificationCenter = .default, didResetHandler: ((Notification) -> Void)? = nil) {
        self.notificationCenter = notificationCenter
        self.didResetHandler = didResetHandler

        observers = [
            observe(DefaultSession.sessionWillResetNotification),
            observe(DefaultSession.sessionDidResetNotification)
        ]
    }

    deinit {
        for observer in observers {
            notificationCenter.removeObserver(observer)
        }
    }


    // MARK: - Recorded posts

    /// The recorded posts whose `object` or previous session ID is one of the given IDs, in posting order.
    func posts(naming sessionIds: Set<String>) -> [Post] {
        lock.withLock { recorded }
            .filter { post in
                [post.sessionId, post.previousSessionId].contains { $0.map(sessionIds.contains) ?? false }
            }
    }

    /// The recorded will-reset posts whose `object` or previous session ID is one of the given IDs, in posting order.
    func willResets(naming sessionIds: Set<String>) -> [Post] {
        posts(naming: sessionIds)
            .filter { $0.name == DefaultSession.sessionWillResetNotification }
    }

    /// The recorded did-reset posts whose `object` or previous session ID is one of the given IDs, in posting order.
    func didResets(naming sessionIds: Set<String>) -> [Post] {
        posts(naming: sessionIds)
            .filter { $0.name == DefaultSession.sessionDidResetNotification }
    }

    /// Every did-reset post recorded by an isolated notification center, in posting order.
    func didResets() -> [Post] {
        lock.withLock { recorded }
            .filter { $0.name == DefaultSession.sessionDidResetNotification }
    }


    // MARK: - Private methods

    private func observe(_ name: Notification.Name) -> NSObjectProtocol {
        notificationCenter.addObserver(forName: name, object: nil, queue: nil) { [weak self] notification in
            self?.record(notification)
        }
    }

    private func record(_ notification: Notification) {
        let post = Post(
            name: notification.name,
            sessionId: notification.object as? String,
            previousSessionId: notification.userInfo?[DefaultSession.previousSessionIdUserInfoKey] as? String,
            hasUserInfo: notification.userInfo != nil,
            isMainThread: Thread.isMainThread
        )

        lock.withLock {
            recorded.append(post)
        }

        if notification.name == DefaultSession.sessionDidResetNotification {
            didResetHandler?(notification)
        }
    }
}
