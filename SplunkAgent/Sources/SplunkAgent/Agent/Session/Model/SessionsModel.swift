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

#if os(iOS) || os(tvOS) || os(visionOS)
    import UIKit
#endif

/// Stores and manages available sessions.
///
/// Every read and write of the session list, including a merge with the stored list, goes through one lock.
class SessionsModel {

    // MARK: - Types

    /// The result of reading the stored session list.
    private enum StoredList {
        case read([SessionItem])
        case nothingStored
        case undecodable(Error)
    }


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

    /// Guards the session list and the held-write state.
    private let lock = NSLock()

    /// The session list, read and written only under ``lock``.
    private var storedSessions: [SessionItem]

    /// Whether writes wait until the stored list can be read, after the initializer read nothing.
    private var isHoldingWrites = false

    /// Whether a write was asked for while writes were held.
    private var hasHeldWrite = false

    private let notificationCenter: NotificationCenter
    private let protectedDataState: () -> ProtectedDataState
    private var protectedDataObserver: NSObjectProtocol?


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
    /// unlock after a restart. Then ``sessions`` holds no earlier sessions at launch, even if earlier sessions
    /// existed; they are merged in later, if the list can be read later in this run.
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
    ///   - notificationCenter: The center that posts `protectedDataDidBecomeAvailableNotification`.
    ///   - protectedDataState: Reads whether protected data is available; called on the main thread.
    init(
        named: String = "sessions",
        storage: KeyValueStorage = UserDefaultsStorage(),
        notificationCenter: NotificationCenter = .default,
        protectedDataState: @escaping () -> ProtectedDataState = ProtectedDataState.current
    ) {
        storageKey = named
        self.storage = storage
        self.notificationCenter = notificationCenter
        self.protectedDataState = protectedDataState

        // Adds previously cached data
        let storedList = Self.read(from: storage, forKey: named)

        switch storedList {
        case let .read(sessions):
            storedSessions = sessions
            didReadStoredSessions = true

        case .nothingStored:
            storedSessions = []
            didReadStoredSessions = false
            holdWritesUntilStorageIsReadable()

        case let .undecodable(error):
            // The stored value is there but never decodes, so the next save replaces it
            storedSessions = []
            didReadStoredSessions = false
            readFailure = error
        }
    }

    deinit {
        if let protectedDataObserver {
            notificationCenter.removeObserver(protectedDataObserver)
        }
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
    /// While writes are held, it only records that a write is due (see ``holdWritesUntilStorageIsReadable()``).
    func sync() {
        lock.withLock {
            guard !isHoldingWrites else {
                hasHeldWrite = true

                return
            }

            writeLocked()
        }
    }

    /// Performs a cache purge by deleting entries that are too old or bloated.
    func purge() {
        lock.withLock {
            purgeLocked()
        }
    }

    /// Returns ``readFailure`` and clears it, so the error is reported only once.
    func takeReadFailure() -> Error? {
        defer { readFailure = nil }

        return readFailure
    }
}


extension SessionsModel {

    // MARK: - Held writes

    /// Holds writes after the initializer read nothing, until it is known whether a list is stored.
    ///
    /// Before the first unlock after a restart, and while the system prewarms an app, `UserDefaults` reads
    /// nothing, and a write then can replace the stored list. So this run writes nothing until protected data
    /// is available. If it is available now, nothing is stored and the hold ends at once. Otherwise
    /// `protectedDataDidBecomeAvailableNotification` ends it, after the stored list is read and merged.
    private func holdWritesUntilStorageIsReadable() {
        lock.withLock {
            isHoldingWrites = true
        }

        #if os(iOS) || os(tvOS) || os(visionOS)
            protectedDataObserver = notificationCenter.addObserver(
                forName: UIApplication.protectedDataDidBecomeAvailableNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.endHeldWrites(emptyReadMeansNothingStored: false)
            }
        #endif

        checkProtectedData(isRetry: false)
    }

    /// Ends the hold if protected data is available, reading the state on the main thread.
    ///
    /// Before the application object exists, as in a SwiftUI `App.init`, it reads again after one turn of the
    /// main queue; if there is still no application object then, this is not a UIKit app.
    private func checkProtectedData(isRetry: Bool) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.checkProtectedData(isRetry: isRetry)
            }

            return
        }

        switch protectedDataState() {
        case .available:
            endHeldWrites(emptyReadMeansNothingStored: true)

        case .unavailable:
            // The availability notification ends the hold
            break

        case .notYetKnown where isRetry:
            endHeldWrites(emptyReadMeansNothingStored: true)

        case .notYetKnown:
            DispatchQueue.main.async { [weak self] in
                self?.checkProtectedData(isRetry: true)
            }
        }
    }

    /// Reads the stored list again, merges it with this run's sessions, and writes them.
    ///
    /// - Parameter emptyReadMeansNothingStored: `true` when protected data is known to be available, so an
    ///   empty read means that nothing is stored. After the availability notification an empty read is not
    ///   trusted: writes stay held, and this run writes nothing.
    private func endHeldWrites(emptyReadMeansNothingStored: Bool) {
        lock.withLock {
            guard isHoldingWrites else {
                return
            }

            switch Self.read(from: storage, forKey: storageKey) {
            case let .read(stored):
                storedSessions = Self.merge(stored: stored, current: storedSessions)
                purgeLocked()
                hasHeldWrite = true

            case .nothingStored:
                guard emptyReadMeansNothingStored else {
                    return
                }

            case .undecodable:
                break
            }

            isHoldingWrites = false

            if let protectedDataObserver {
                notificationCenter.removeObserver(protectedDataObserver)
                self.protectedDataObserver = nil
            }

            if hasHeldWrite {
                writeLocked()
            }
        }
    }

    /// The stored records, then this run's records that the stored list does not have.
    ///
    /// This run could not close the newest stored record at its start, so the merge closes it if it is open.
    private static func merge(stored: [SessionItem], current: [SessionItem]) -> [SessionItem] {
        var merged = stored

        if let lastIndex = merged.indices.last, !(merged[lastIndex].closed ?? false) {
            merged[lastIndex].closed = true
        }

        let storedIds = Set(stored.map(\.id))
        merged.append(contentsOf: current.filter { !storedIds.contains($0.id) })

        return merged
    }
}


extension SessionsModel {

    // MARK: - Storage utils

    /// Reads the stored session list.
    ///
    /// The whole array is stored under one key, so an undecodable value stays there until the next save
    /// replaces it.
    ///
    /// - Parameters:
    ///   - storage: The storage to read from.
    ///   - key: The key of the stored session list.
    ///
    /// - Returns: The stored sessions, or why there are none.
    private static func read(from storage: KeyValueStorage, forKey key: String) -> StoredList {
        do {
            let sessions: [SessionItem]? = try storage.read(forKey: key)

            return sessions.map { .read($0) } ?? .nothingStored
        }
        catch {
            return .undecodable(error)
        }
    }

    /// Writes the session list; call it under ``lock``.
    private func writeLocked() {
        try? storage.update(storedSessions, forKey: storageKey)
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
