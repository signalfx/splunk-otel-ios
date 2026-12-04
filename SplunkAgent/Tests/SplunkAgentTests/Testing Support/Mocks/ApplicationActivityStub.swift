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

/// An application state that a test sets and changes, read by a `DefaultSession` through ``read()``.
///
/// With `unknownOffMainThread`, a read off the main thread is `.unknown`, as the real read is. Use it
/// from one thread at a time.
final class ApplicationActivityStub {

    // MARK: - Public

    /// The state that the next ``read()`` returns.
    var activity: ApplicationActivity

    /// Whether a read off the main thread returns `.unknown` instead of ``activity``.
    let unknownOffMainThread: Bool

    /// How many times the session has read the state.
    private(set) var readCount = 0


    // MARK: - Initialization

    init(_ activity: ApplicationActivity, unknownOffMainThread: Bool = false) {
        self.activity = activity
        self.unknownOffMainThread = unknownOffMainThread
    }


    // MARK: - Reading

    func read() -> ApplicationActivity {
        readCount += 1

        if unknownOffMainThread, !Thread.isMainThread {
            return .unknown
        }

        return activity
    }
}
