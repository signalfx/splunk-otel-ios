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

internal import CiscoLogger
import Foundation
internal import SplunkCommon

/// The class implements a single persistent key-value store
/// using standard `UserDefaults` database services.
final class UserDefaultsStorage: KeyValueStorage {

    // MARK: - Private

    private let userDefaults = UserDefaults.standard
    private let lock = NSLock()
    private var storedKeysPrefix: String? = "\(PackageIdentifier.default)."

    private let logger = DefaultLogAgent(poolName: PackageIdentifier.instance(), category: "Agent")


    // MARK: - Public

    /// Defines prefix for all entries managed by this instance.
    ///
    /// - Note: This prefix is used only internally in the preferences `.plist` file.
    var keysPrefix: String? {
        get { lock.withLock { storedKeysPrefix } }
        set { lock.withLock { storedKeysPrefix = newValue } }
    }

    /// Takes a snapshot of the prefix for reading and replacing values.
    func makeReadWriteAccess() -> ReadWriteAccess {
        ReadWriteAccess(keysPrefix: keysPrefix, logger: logger)
    }


    // MARK: - KeyValueStorage methods

    func insert(_ value: Codable, forKey key: String) throws {
        let storageKey = storageKey(for: key)

        // Verifies that there is no data for this key yet
        guard userDefaults.data(forKey: storageKey) == nil else {
            logger.log(level: .info) {
                "Insert operation for key: \(storageKey) failed due to duplicate data present."
            }

            throw KeyValueStorageError.insertIntoExistingKey
        }

        // Save new record into storage
        guard let data = try? JSONEncoder().encode(value) else {
            logger.log(level: .info) {
                "Insert operation for key: \(storageKey) failed while encoding data."
            }

            throw KeyValueStorageError.dataSerializationFailure
        }

        userDefaults.set(data, forKey: storageKey)
    }

    func read<T: Codable>(forKey key: String) throws -> T? {
        try Self.read(from: userDefaults, forKey: storageKey(for: key), logger: logger)
    }

    func update(_ value: Codable, forKey key: String) throws {
        try Self.update(value, in: userDefaults, forKey: storageKey(for: key), logger: logger)
    }

    func delete(forKey key: String) throws {
        let storageKey = storageKey(for: key)

        // Verifies that there is data for this key
        guard userDefaults.data(forKey: storageKey) != nil else {
            logger.log(level: .info) {
                "Delete operation for key: \(storageKey) failed due to missing data."
            }

            throw KeyValueStorageError.noValueForKey
        }

        // Deletes record from storage
        userDefaults.removeObject(forKey: storageKey)
    }


    // MARK: - Private methods

    private func storageKey(for key: String) -> String {
        (keysPrefix ?? "") + key
    }

    private static func read<T: Codable>(from defaults: UserDefaults, forKey key: String, logger: DefaultLogAgent) throws -> T? {
        guard let data = defaults.data(forKey: key) else {
            return nil
        }

        guard let value = try? JSONDecoder().decode(T.self, from: data) else {
            logDecodeFailure(forKey: key, as: T.self, logger: logger)
            throw KeyValueStorageError.storedTypeMismatch
        }

        return value
    }

    private static func logDecodeFailure(forKey key: String, as type: Any.Type, logger: DefaultLogAgent) {
        let typeName = String(describing: type)
        logger.log(level: .info) {
            "Read operation for key: \(key) failed while decoding data for type \(typeName)."
        }
    }

    private static func update(_ value: Codable, in defaults: UserDefaults, forKey key: String, logger: DefaultLogAgent) throws {
        guard let data = try? JSONEncoder().encode(value) else {
            logger.log(level: .info) {
                "Update operation for key: \(key) failed while encoding data."
            }

            throw KeyValueStorageError.dataSerializationFailure
        }

        defaults.set(data, forKey: key)
    }
}


extension UserDefaultsStorage {

    /// Reads and replaces values under an immutable prefix in standard preferences.
    ///
    /// Session history can share this checked `Sendable` value across queues. It captures the
    /// prefix by value and resolves `UserDefaults.standard` inside each preferences operation.
    /// A later change to the original storage's prefix cannot redirect an existing history reader or writer.
    struct ReadWriteAccess: Sendable {

        private let keysPrefix: String?
        private let logger: DefaultLogAgent

        init(
            keysPrefix: String? = "\(PackageIdentifier.default).",
            logger: DefaultLogAgent = DefaultLogAgent(poolName: PackageIdentifier.instance(), category: "Agent")
        ) {
            self.keysPrefix = keysPrefix
            self.logger = logger
        }

        func read<T: Codable>(forKey key: String) throws -> T? {
            try UserDefaultsStorage.read(from: .standard, forKey: (keysPrefix ?? "") + key, logger: logger)
        }

        func data(forKey key: String) -> Data? {
            UserDefaults.standard.data(forKey: (keysPrefix ?? "") + key)
        }

        func logDecodeFailure(forKey key: String, as type: Any.Type) {
            UserDefaultsStorage.logDecodeFailure(forKey: (keysPrefix ?? "") + key, as: type, logger: logger)
        }

        func update(_ value: Codable, forKey key: String) throws {
            try UserDefaultsStorage.update(value, in: .standard, forKey: (keysPrefix ?? "") + key, logger: logger)
        }
    }
}
