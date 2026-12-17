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

    /// A session keeps its record private.
    ///
    /// A read waits for a complete transaction on the session queue.
    /// Unchecked Sendable covers only the stored record, which is accessed on the queue.
    /// The record can use a checked lock-backed container after the deployment floor allows it,
    /// provided reads still wait for the session's current transaction.
    final class CurrentRecord: @unchecked Sendable {
        let queue: DispatchQueue
        private let key = DispatchSpecificKey<Void>()
        private var storedItem: SessionItem?

        init(queueName: String) {
            queue = DispatchQueue(label: queueName)
            queue.setSpecific(key: key, value: ())
        }

        var item: SessionItem? {
            get { synchronized { storedItem } }
            set { synchronized { storedItem = newValue } }
        }

        func synchronized<T>(_ block: () -> T) -> T {
            if DispatchQueue.getSpecific(key: key) != nil {
                return block()
            }

            return queue.sync(execute: block)
        }
    }
}
