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

    // MARK: - Reset notifications

    /// Posts the did-reset notification of the initial session, held by ``scheduleSessionStart()``.
    ///
    /// `SplunkRum.install` calls this method after it has set `SplunkRum.shared`, so an observer can
    /// read the installed agent there. On the main thread, the notification is posted before this
    /// method returns. From another thread, it is posted later on the main queue.
    ///
    /// The notification is posted once. A rotation posts it first if it is still held, and the
    /// termination drops it; a later call then posts nothing. `install` calls ``startRefreshing()``
    /// only after this method, so a session that `install` starts cannot rotate before it: lifecycle
    /// changes before then are only recorded.
    func releaseInitialSessionNotification() {
        resetNotifications.releaseHeld()
    }
}
