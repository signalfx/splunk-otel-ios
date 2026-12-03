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
import Testing

@testable import SplunkAgent

/// The order of the did-reset notifications that `SessionResetNotifications` posts.
///
/// The tests run on the main thread, where the notifications are posted, and use a center of their own.
@MainActor
struct SessionResetNotificationsTests {

    /// A did-reset that an observer posts during another did-reset waits until that one has reached every observer.
    @Test
    func didResetFromObserverWaitsForCurrentPost() {
        let center = NotificationCenter()
        let notifications = SessionResetNotifications(notificationCenter: center)
        let postingRecorder = SessionResetRecorder(notificationCenter: center) { notification in
            if notification.object as? String == "first" {
                notifications.enqueue(.init(sessionId: "second", previousSessionId: "first"))
                notifications.postQueuedOnMainThread()
            }
        }
        let passiveRecorder = SessionResetRecorder(notificationCenter: center)

        notifications.enqueue(.init(sessionId: "first", previousSessionId: nil))
        notifications.postQueuedOnMainThread()

        let expected: [SessionResetRecorder.Post] = [.didReset("first"), .didReset("second", previous: "first")]
        #expect(postingRecorder.posts(naming: ["first", "second"]) == expected)
        #expect(passiveRecorder.posts(naming: ["first", "second"]) == expected)
    }
}
