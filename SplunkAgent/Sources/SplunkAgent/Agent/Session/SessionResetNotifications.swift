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

/// Posts the session's will-reset and did-reset notifications in the order of the session changes.
///
/// Did-reset notifications are posted on the main thread. Each one goes through a first-in,
/// first-out queue that only the main thread empties, so a notification posted on the main thread
/// never overtakes an earlier one that still waits for the main queue. A session change enqueues
/// its notification while it holds the session's access queue, so the queue order is the order of
/// the changes, and posts the queue after it has released the access queue, so observers never run
/// inside it. The did-reset notification of the initial session can be held until the agent is installed.
///
/// The lock is taken after the session's access queue, never before it, and nothing is called out while
/// it is held.
///
/// Will-reset notifications are posted at once, on the calling thread.
///
/// When an observer of a did-reset notification causes another change, the did-reset notification of
/// that change is posted after the current one has reached every observer. Its will-reset notification
/// is posted at once, so the observers that come after that observer receive it before the current
/// did-reset notification. No public API can change the session from an observer.
///
/// `@unchecked Sendable`: the held and queued notifications, and whether they are being posted, are
/// guarded by `lock`; the other stored properties are constants. Under Swift 6, a `Mutex` (iOS 18)
/// would let the compiler check this.
final class SessionResetNotifications: @unchecked Sendable {

    #if compiler(>=6.0)
        typealias AfterDelivery = @MainActor @Sendable () -> Void
    #else
        typealias AfterDelivery = @Sendable () -> Void
    #endif

    // MARK: - Did-reset content

    /// The content of one did-reset notification.
    struct DidReset: Sendable {

        /// The ID of the new current session, posted as the notification's `object`; `nil` after a session
        /// ended without a replacement.
        let sessionId: String?

        /// The `session.previous_id` of the new session's `session.start` event, or the ID of the session that
        /// ended without a replacement; `nil` when there is none.
        let previousSessionId: String?

        /// The internal transition notification posted just before this did-reset notification, if any.
        ///
        /// Posting it from the same queue keeps the internal notifications in the order of the public ones.
        /// Posting it first lets the agent's observers update their state before the app's observers of the
        /// did-reset notification run.
        var transition: SessionTransition?

        /// Runs on the main thread after both notifications have reached their observers.
        var afterDelivery: AfterDelivery?

        /// The notification's `userInfo`: the previous session ID, or `nil` when there is none.
        var userInfo: [String: String]? {
            previousSessionId.map { [DefaultSession.previousSessionIdUserInfoKey: $0] }
        }
    }


    // MARK: - Private

    /// The center that both notifications are posted on.
    private let notificationCenter: NotificationCenter

    private let lock = NSLock()

    /// The did-reset notification of the initial session, held until ``releaseHeld()``.
    private var held: DidReset?

    /// Did-reset notifications waiting to be posted on the main thread, oldest first.
    private var queued: [DidReset] = []

    /// Whether the main thread is already posting the queued did-reset notifications.
    private var isPostingQueued = false


    // MARK: - Initialization

    /// Creates the poster.
    ///
    /// - Parameter notificationCenter: The center to post on. The agent's session uses `.default`, where
    ///   the public notification names are observed.
    init(notificationCenter: NotificationCenter = .default) {
        self.notificationCenter = notificationCenter
    }


    // MARK: - Will-reset

    /// Posts the will-reset notification for the closing session on the calling thread.
    ///
    /// To announce earlier changes first, call ``releaseHeld()`` before this method. An observer of
    /// those changes can replace the closing session, so check that it is still current.
    func postWillReset(closingSessionId: String) {
        notificationCenter.post(
            name: DefaultSession.sessionWillResetNotification,
            object: closingSessionId
        )
    }


    // MARK: - Did-reset

    /// Adds a did-reset notification to the queue, after the ones already queued.
    ///
    /// Nothing is posted until ``postQueuedOnMainThread()``. The method takes only this object's lock and
    /// calls nothing out, so it can be called while the session's access queue is held.
    func enqueue(_ didReset: DidReset) {
        lock.withLock {
            queued.append(didReset)
        }
    }

    /// Holds a did-reset notification until ``releaseHeld()``.
    func hold(_ didReset: DidReset) {
        lock.withLock {
            held = didReset
        }
    }

    /// Posts the held did-reset notification, if there is one, after the ones already queued.
    ///
    /// On the main thread, the queue is posted before this method returns, unless an observer of a
    /// did-reset notification calls this method: then it is posted after that one has reached every
    /// observer. From another thread, it is posted later on the main queue.
    func releaseHeld() {
        lock.withLock {
            if let held {
                queued.append(held)
                self.held = nil
            }
        }

        postQueuedOnMainThread()
    }

    /// Drops the held did-reset notification, so it is never posted.
    func dropHeld() {
        lock.withLock {
            held = nil
        }
    }

    /// Posts the queued did-reset notifications on the main thread, oldest first.
    ///
    /// On the main thread, they are posted before this method returns, unless an observer of a
    /// did-reset notification calls this method: then they are posted after that one has reached every
    /// observer. From another thread, they are posted later on the main queue.
    ///
    /// Do not call it while the session's access queue is held: observers run in this call.
    func postQueuedOnMainThread() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { @MainActor [weak self] in
                self?.postQueued()
            }

            return
        }

        #if compiler(>=6.0)
            MainActor.assumeIsolated {
                postQueued()
            }
        #else
            // The Swift 5.9 executor check requires iOS 17. The caller checks the main thread.
            postQueued()
        #endif
    }


    // MARK: - Private methods

    /// Posts the queued did-reset notifications on the main thread, oldest first.
    ///
    /// Each notification leaves the queue before it is posted, outside the lock. When an observer
    /// causes another change, this method is called again during the post and returns at once; the
    /// loop below then posts that change after the current notification has reached every observer.
    #if compiler(>=6.0)
        @MainActor
    #endif
    private func postQueued() {
        guard startPostingQueued() else {
            return
        }

        defer {
            lock.withLock {
                isPostingQueued = false
            }
        }

        while let didReset = nextQueued() {
            // The transition goes first on purpose: every internal handler of it runs before the app's
            // observers of the did-reset notification. The Session Replay proxy can handle its
            // recording requests before those observers run.
            if let transition = didReset.transition {
                notificationCenter.post(name: DefaultSession.sessionTransitionNotification, object: transition)
            }

            notificationCenter.post(
                name: DefaultSession.sessionDidResetNotification,
                object: didReset.sessionId,
                userInfo: didReset.userInfo
            )

            didReset.afterDelivery?()
        }
    }

    /// Marks the queued notifications as being posted; `false` when they already are.
    private func startPostingQueued() -> Bool {
        lock.withLock {
            guard !isPostingQueued else {
                return false
            }

            isPostingQueued = true
            return true
        }
    }

    private func nextQueued() -> DidReset? {
        lock.withLock {
            queued.isEmpty ? nil : queued.removeFirst()
        }
    }
}
