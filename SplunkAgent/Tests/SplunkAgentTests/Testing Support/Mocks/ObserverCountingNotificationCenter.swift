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

/// A notification center that records block observer registration and removal.
///
/// Every read and write of the added and removed token lists takes `lock`. The inspection APIs
/// expose only counts and match results. Registration and removal call into Foundation outside the lock.
///
/// With a Swift 6 toolchain and test targets that support `Synchronization.Mutex` (iOS 18 and
/// corresponding platform versions), a checked `Sendable` recorder can hold the bookkeeping in
/// a mutex. It must account for ownership of the non-Sendable tokens and preserve their lifetimes
/// and identity matching. Swift still requires subclasses to restate `NotificationCenter`'s inherited
/// `@unchecked Sendable` conformance. To remove the declaration, inject a recorder that wraps a
/// `NotificationCenter` and forwards observer registration and removal.
final class ObserverCountingNotificationCenter: NotificationCenter, @unchecked Sendable {

    private let lock = NSLock()
    private var addedObservers: [NSObjectProtocol] = []
    private var removedObservers: [Any] = []

    var addedObserverCount: Int {
        lock.withLock { addedObservers.count }
    }

    var removedObserverCount: Int {
        lock.withLock { removedObservers.count }
    }

    /// Whether every token that was added has been removed.
    var hasRemovedAllAddedObservers: Bool {
        lock.withLock {
            addedObservers.allSatisfy { added in
                removedObservers.contains { ($0 as AnyObject) === added }
            }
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
        lock.withLock { addedObservers.append(observer) }

        return observer
    }

    override func removeObserver(_ observer: Any) {
        lock.withLock { removedObservers.append(observer) }
        super.removeObserver(observer)
    }
}
