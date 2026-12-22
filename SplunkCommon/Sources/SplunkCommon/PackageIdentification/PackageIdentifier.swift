//
/*
Copyright 2025 Splunk Inc.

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

/// Implements internal package identification for the Splunk Agent.
public struct PackageIdentifier: PackageIdentification {

    /// Holds the process identifier for synchronous callers on all deployment targets.
    ///
    /// Every read and write of `storedValue` takes `lock`, and callers receive a `String` value.
    /// Once the package requires a Swift 6 toolchain and deployment targets that support
    /// `Synchronization.Mutex` (iOS 18 and corresponding platform versions), store the string in
    /// a `let Mutex<String>` and use checked `Sendable` while keeping the accessors synchronous.
    private final class DefaultIdentifier: @unchecked Sendable {

        private let lock = NSLock()
        private var storedValue = "com.splunk.rum"

        var value: String {
            get { lock.withLock { storedValue } }
            set { lock.withLock { storedValue = newValue } }
        }
    }

    private static let defaultIdentifier = DefaultIdentifier()


    // MARK: - Package identification

    public static var `default`: String {
        get { defaultIdentifier.value }
        set { defaultIdentifier.value = newValue }
    }


    // MARK: - Package identification methods

    public static func `default`(named: String) -> String {
        let namespace = `default`

        guard !named.isEmpty else {
            return namespace
        }

        return "\(namespace).\(named)"
    }
}
