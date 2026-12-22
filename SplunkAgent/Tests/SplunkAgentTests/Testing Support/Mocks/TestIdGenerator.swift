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

/// Produces numbered session IDs by default and can replay a fixed list for a test.
///
/// The lock guards the position. A Swift Mutex could provide checked conformance
/// once the minimum OS supports it.
final class TestIdGenerator: @unchecked Sendable {

    // MARK: - Private

    private let lock = NSLock()
    private let ids: [String]?
    private let fallback: String
    private var position = 0


    // MARK: - Initialization

    init(ids: [String]? = nil, fallback: String = "") {
        self.ids = ids
        self.fallback = fallback
    }


    // MARK: - ID generation

    func make() -> String {
        lock.withLock {
            if let ids {
                guard position < ids.count else {
                    return fallback
                }

                defer { position += 1 }

                return ids[position]
            }

            position += 1

            return "session-\(position)"
        }
    }
}
