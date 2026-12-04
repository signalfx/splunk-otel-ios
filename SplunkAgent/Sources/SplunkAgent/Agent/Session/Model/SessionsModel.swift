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

/// Stores and manages available sessions.
///
/// Every read and change of the session list goes through one lock.
/// Writes to storage happen outside the lock: `UserDefaults` posts `didChangeNotification` before `set`
/// returns, and an observer of it can read the session list, as `Session.sessionId(for:)` does.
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
    private let logger = DefaultLogAgent(poolName: PackageIdentifier.instance(), category: "Agent")

    /// Guards the session list and the write state.
    private let lock = NSLock()

    /// The session list, read and written only under ``lock``.
    private var storedSessions: [SessionItem]

    /// Whether the list changed since a writer last took it to write.
    private var hasPendingWrite = false

    /// Whether a thread is writing the list; that thread also writes the lists asked for meanwhile.
    private var isWriting = false


    // MARK: - Public

    /// An array of all available sessions in this instance.
    var sessions: [SessionItem] {
        get {
            lock.withLock { storedSessions }
        }
        set {
            lock.withLock { storedSessions = newValue }
        }
    }

    /// Whether the initializer read and decoded a stored session list.
    ///
    /// It is `false` when nothing was stored, or the stored list could not be decoded. Nothing is stored
    /// at the first run, and also while the storage cannot be read yet, as `UserDefaults` before the first
    /// unlock after a restart. Then ``sessions`` holds no earlier sessions, even if earlier sessions existed.
    let didReadStoredSessions: Bool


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
        let readSessions = Self.read(from: storage, forKey: named, logger: logger)
        storedSessions = readSessions ?? []
        didReadStoredSessions = readSessions != nil
    }
}


extension SessionsModel {

    // MARK: - Session list changes

    /// Adds a session at the end of the list.
    func append(_ session: SessionItem) {
        lock.withLock {
            storedSessions.append(session)
        }
    }

    /// Replaces the record that has the same identifier as the given session.
    func update(_ session: SessionItem) {
        lock.withLock {
            if let index = storedSessions.firstIndex(where: { $0.id == session.id }) {
                storedSessions[index] = session
            }
        }
    }


    // MARK: - Storage management

    /// Saves actual state into permanent cache.
    ///
    /// While another thread writes, that thread also writes this change, after its current write, and this
    /// call returns at once (see ``writePendingLists()``).
    func sync() {
        let mustWrite = lock.withLock {
            requestWriteLocked()
        }

        if mustWrite {
            writePendingLists()
        }
    }

    /// Performs a cache purge by deleting entries that are too old or bloated.
    func purge() {
        lock.withLock {
            purgeLocked()
        }
    }
}


extension SessionsModel {

    // MARK: - Storage utils

    /// Reads model data from cache.
    ///
    /// A decode failure is logged and yields `nil`, as does a missing value. The whole array is stored
    /// under one key, so the bad value stays there until the next save replaces it.
    ///
    /// - Parameters:
    ///   - storage: The storage to read from.
    ///   - key: The key of the stored session list.
    ///   - logger: The logger for a decode failure.
    ///
    /// - Returns: The stored sessions, or `nil` when none could be read.
    private static func read(from storage: KeyValueStorage, forKey key: String, logger: DefaultLogAgent) -> [SessionItem]? {
        do {
            return try storage.read(forKey: key)
        }
        catch {
            logger.log(level: .error) {
                "Could not decode stored sessions, so session history starts empty: \(error)"
            }

            return nil
        }
    }

    /// Records that the list must be written, and returns whether the caller must then call
    /// ``writePendingLists()``, as no other thread is writing; call it under ``lock``.
    private func requestWriteLocked() -> Bool {
        hasPendingWrite = true

        guard !isWriting else {
            return false
        }

        isWriting = true

        return true
    }

    /// Writes the newest list until no write is pending; call it without holding ``lock``.
    ///
    /// Only one thread writes at a time, so a write never replaces a newer list. A `sync()` from a
    /// `didChangeNotification` observer during a write only sets a pending write, which this loop writes next.
    private func writePendingLists() {
        while let list = lock.withLock({ () -> [SessionItem]? in
            // No pending write ends this writer's turn
            isWriting = hasPendingWrite
            defer { hasPendingWrite = false }

            return hasPendingWrite ? storedSessions : nil
        }) {
            try? storage.update(list, forKey: storageKey)
        }
    }

    /// Deletes records that are too old or too many; call it under ``lock``.
    private func purgeLocked() {
        // Too old records
        let monthAgo = Date() - Self.maxDataLifetime
        deleteLocked(before: monthAgo)

        // Exceeding capacity
        deleteLocked(exceedingOrder: Self.maxDataCapacity)
    }

    /// Deletes all records that were created before the specified date.
    ///
    /// - Parameter timestamp: The decisive moment for deleting records.
    func delete(before timestamp: Date) {
        lock.withLock {
            deleteLocked(before: timestamp)
        }
    }

    /// Deletes all old records whose number exceeds the specified number.
    ///
    /// - Parameter position: Position in ordered data from newest to oldest.
    func delete(exceedingOrder position: Int) {
        lock.withLock {
            deleteLocked(exceedingOrder: position)
        }
    }

    private func deleteLocked(before timestamp: Date) {
        storedSessions.removeAll { item in
            item.start <= timestamp
        }
    }

    private func deleteLocked(exceedingOrder position: Int) {
        guard storedSessions.count > position else {
            return
        }

        // At first we need to order data by start timestamp
        let orderedSessions = storedSessions.sorted { firstItem, secondItem in
            firstItem.start < secondItem.start
        }

        // Creates and updates list of session items without
        // too old items according to their desired order
        let firstUsedIndex = storedSessions.count - position
        let updatedSlice = orderedSessions[firstUsedIndex ..< storedSessions.count]
        let updatedSessions = Array(updatedSlice)

        storedSessions = updatedSessions
    }
}
