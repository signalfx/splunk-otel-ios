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

/// A value shared by a test and the threads it starts.
///
/// The lock guards the stored value, and the Sendable constraint lets callers safely use a copy
/// after the lock is released. A Mutex can replace the unchecked conformance when the minimum OS supports it.
final class LockedValue<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storedValue: Value

    var value: Value {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storedValue
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            storedValue = newValue
        }
    }

    init(_ value: Value) {
        storedValue = value
    }
}


extension LockedValue where Value == Bool {
    /// Changes a false flag to true once, even when several callbacks compete.
    func setIfFalse() -> Bool {
        lock.withLock {
            guard !storedValue else {
                return false
            }

            storedValue = true
            return true
        }
    }
}
