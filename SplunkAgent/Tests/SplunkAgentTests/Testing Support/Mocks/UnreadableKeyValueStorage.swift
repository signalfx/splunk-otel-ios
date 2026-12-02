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

/// A key-value storage that reads nothing until it is made readable, and passes every write to the storage it wraps.
///
/// It stands for `UserDefaults` that cannot be read yet, as before the first unlock after a restart,
/// while the writes of that launch still reach the stored values.
final class UnreadableKeyValueStorage: KeyValueStorage {

    // MARK: - Private

    private let wrapped: KeyValueStorage


    // MARK: - Public

    /// Whether reads reach the wrapped storage, as after the first unlock.
    var isReadable = false


    // MARK: - Initialization

    init(wrapping wrapped: KeyValueStorage) {
        self.wrapped = wrapped
    }


    // MARK: - KeyValueStorage

    func insert(_ value: Codable, forKey key: String) throws {
        try wrapped.insert(value, forKey: key)
    }

    func read<T: Codable>(forKey key: String) throws -> T? {
        guard isReadable else {
            return nil
        }

        return try wrapped.read(forKey: key)
    }

    func update(_ value: Codable, forKey key: String) throws {
        try wrapped.update(value, forKey: key)
    }

    func delete(forKey key: String) throws {
        try wrapped.delete(forKey: key)
    }
}
