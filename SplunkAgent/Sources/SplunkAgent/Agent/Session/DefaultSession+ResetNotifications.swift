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

    /// Posts the notifications of the first session, held since ``activate(waitsForInstall:)``.
    ///
    /// `SplunkRum.install` calls this method after it has set `SplunkRum.shared`, so an observer can
    /// read the installed agent there. On the main thread, the did-reset notification is posted before
    /// this method returns. From another thread, it is posted later on the main queue. The internal
    /// transition notification precedes it.
    ///
    /// The notifications are posted once. A rotation or an end posts them first if they are still held,
    /// and the termination drops them; a later call then posts nothing. `install` calls
    /// ``startRefreshing()`` only after this method, so a session that `install` starts cannot rotate
    /// before it: lifecycle changes before then are only recorded.
    func releaseInitialSessionNotification() {
        resetNotifications.releaseHeld()
    }

    /// Drops the held notifications of the first session, so they are never posted.
    func dropInitialSessionNotification() {
        resetNotifications.dropHeld()
    }
}
