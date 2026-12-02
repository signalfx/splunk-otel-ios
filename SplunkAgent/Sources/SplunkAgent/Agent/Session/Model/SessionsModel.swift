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

/// Stores and manages available sessions.
class SessionsModel {

    // MARK: - Static constants

    /// Maximum number of managed sessions.
    static let maxDataCapacity: Int = 100

    /// Maximum lifetime of managed records.
    ///
    /// The value corresponds to 31 days.
    static let maxDataLifetime: TimeInterval = 2_678_400


    // MARK: - Private

    var storage: KeyValueStorage
    let storageKey: String


    // MARK: - Public

    /// An array of all available sessions in this instance.
    var sessions: [SessionItem] = []

    /// Whether the initializer read and decoded a stored session list.
    ///
    /// It is `false` when nothing was stored, or the stored list could not be decoded. Nothing is stored
    /// at the first run, and also while the storage cannot be read yet, as `UserDefaults` before the first
    /// unlock after a restart. Then ``sessions`` holds no earlier sessions, even if earlier sessions existed.
    let didReadStoredSessions: Bool

    /// The error that made reading the stored sessions fail, or `nil`.
    ///
    /// The agent logs it once after activation, when its log processor exists; ``takeReadFailure()`` clears it.
    private(set) var readFailure: Error?


    // MARK: - Initialization

    /// Initializes a new instance that manages sessions.
    ///
    /// - Parameters:
    ///   - named: The `String` with name of this session list.
    ///   - storage: Instance of key-value storage for data persistence.
    init(named: String = "sessions", storage: KeyValueStorage = UserDefaultsStorage()) {
        storageKey = named
        self.storage = storage

        // Adds previously cached data
        let stored = Self.read(from: storage, forKey: named)
        sessions = stored.sessions ?? []
        didReadStoredSessions = stored.sessions != nil
        readFailure = stored.failure
    }
}


extension SessionsModel {

    // MARK: - Storage management

    /// Saves actual state into permanent cache.
    func sync() {
        try? storage.update(sessions, forKey: storageKey)
    }

    /// Performs a cache purge by deleting entries that are too old or bloated.
    func purge() {
        // Too old records
        let monthAgo = Date() - Self.maxDataLifetime
        delete(before: monthAgo)

        // Exceeding capacity
        delete(exceedingOrder: Self.maxDataCapacity)
    }
}


extension SessionsModel {

    // MARK: - Storage utils

    /// Reads model data from cache.
    ///
    /// A decode failure yields `nil`, as does a missing value, and is returned with it, so the agent can log
    /// it once after activation, when its log processor exists. The whole array is stored under one key, so
    /// the bad value stays there until the next save replaces it.
    ///
    /// - Parameters:
    ///   - storage: The storage to read from.
    ///   - key: The key of the stored session list.
    ///
    /// - Returns: The stored sessions, or `nil` when none could be read, and the decode error, if any.
    private static func read(from storage: KeyValueStorage, forKey key: String) -> (sessions: [SessionItem]?, failure: Error?) {
        do {
            return try (storage.read(forKey: key), nil)
        }
        catch {
            return (nil, error)
        }
    }

    /// Returns ``readFailure`` and clears it, so the error is reported only once.
    func takeReadFailure() -> Error? {
        defer { readFailure = nil }

        return readFailure
    }

    /// Deletes all records that were created before the specified date.
    ///
    /// - Parameter timestamp: The decisive moment for deleting records.
    func delete(before timestamp: Date) {
        sessions.removeAll { item in
            item.start <= timestamp
        }
    }

    /// Deletes all old records whose number exceeds the specified number.
    ///
    /// - Parameter position: Position in ordered data from newest to oldest.
    func delete(exceedingOrder position: Int) {
        guard sessions.count > position else {
            return
        }

        // At first we need to order data by start timestamp
        let orderedSessions = sessions.sorted { firstItem, secondItem in
            firstItem.start < secondItem.start
        }

        // Creates and updates list of session items without
        // too old items according to their desired order
        let firstUsedIndex = sessions.count - position
        let updatedSlice = orderedSessions[firstUsedIndex ..< sessions.count]
        let updatedSessions = Array(updatedSlice)

        sessions = updatedSessions
    }
}
