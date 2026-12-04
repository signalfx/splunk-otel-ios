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

/// Counts the notifications of one name that are posted on a center while the recorder exists.
///
/// Post on the thread that reads ``postCount``.
final class NotificationRecorder {

    // MARK: - Private

    private let center: NotificationCenter
    private var observer: NSObjectProtocol?


    // MARK: - Public

    /// How many notifications were posted since the recorder was created.
    private(set) var postCount = 0


    // MARK: - Initialization

    init(name: Notification.Name, center: NotificationCenter) {
        self.center = center

        observer = center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
            self?.postCount += 1
        }
    }

    deinit {
        if let observer {
            center.removeObserver(observer)
        }
    }
}
