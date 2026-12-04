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

/// A notification center that records the block observers added to it and the observers removed from it.
///
/// Use it from one thread at a time.
final class ObserverCountingNotificationCenter: NotificationCenter {

    // MARK: - Public

    /// The tokens that ``addObserver(forName:object:queue:using:)`` returned, oldest first.
    private(set) var addedObservers: [NSObjectProtocol] = []

    /// The observers passed to ``removeObserver(_:)``, oldest first.
    private(set) var removedObservers: [Any] = []

    /// Whether every token that was added has been removed.
    var hasRemovedAllAddedObservers: Bool {
        addedObservers.allSatisfy { added in
            removedObservers.contains { ($0 as AnyObject) === added }
        }
    }


    // MARK: - Recording

    override func addObserver(
        forName name: NSNotification.Name?,
        object obj: Any?,
        queue: OperationQueue?,
        using block: @escaping @Sendable (Notification) -> Void
    ) -> any NSObjectProtocol {
        let observer = super.addObserver(forName: name, object: obj, queue: queue, using: block)
        addedObservers.append(observer)

        return observer
    }

    override func removeObserver(_ observer: Any) {
        removedObservers.append(observer)
        super.removeObserver(observer)
    }
}
