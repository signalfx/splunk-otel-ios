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

extension DefaultSessionTests {

    // MARK: - Clock

    /// A clock whose value and advances are serialized by `lock`.
    ///
    /// A Swift Mutex could provide checked conformance once the minimum OS supports it.
    final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var time: Date

        var now: Date {
            lock.withLock { time }
        }

        init(now: Date) {
            time = now
        }

        func advance(by interval: TimeInterval) {
            lock.withLock { time = time.addingTimeInterval(interval) }
        }
    }
}
