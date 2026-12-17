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
/// Every read and change of the session list, including a merge with the stored list, goes through one lock.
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

    /// Guards the session list, the held-write state and the write state.
    private let lock = NSLock()

    /// The session list, read and written only under ``lock``.
    private var storedSessions: [SessionItem]

    /// This run's startup time, also used if the prior sessions become readable later.
    private var startupCutoff: Date?

    /// Whether writes wait until the stored list can be read, after the initializer read nothing.
    private var isHoldingWrites = false

    /// Whether a write was asked for while writes were held.
    private var hasHeldWrite = false

    /// Whether the list changed since a writer last took it to write.
    private var hasPendingWrite = false

    /// Whether a thread is writing the list; that thread also writes the lists asked for meanwhile.
    private var isWriting = false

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

    /// Closes prior history before this run adds any sessions, or retains the cutoff for the later merge.
    @discardableResult
    func prepareForSessionStartup(at timestamp: Date) -> String? {
        lock.withLock {
            startupCutoff = timestamp

            return Self.closePreviousSession(in: &storedSessions, at: timestamp)
        }
    }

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
    /// While another thread writes, that thread also writes this change, after its current write, and this
    /// call returns at once (see ``writePendingLists()``).
    func sync() {
        let mustWrite = lock.withLock {
            guard !isHoldingWrites else {
                hasHeldWrite = true

                return false
            }

            return requestWriteLocked()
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
    /// is available. If it is available now, nothing is stored and the hold ends at once. Otherwise each
    /// `protectedDataDidBecomeAvailableNotification` checks again, and the hold ends once protected data is
    /// available, after the stored list is read and merged.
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
                self?.checkProtectedData(isRetry: false)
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
            endHeldWrites()

        case .unavailable:
            // The next availability notification checks again
            break

        case .notYetKnown where isRetry:
            endHeldWrites()

        case .notYetKnown:
            DispatchQueue.main.async { [weak self] in
                self?.checkProtectedData(isRetry: true)
            }
        }
    }

    /// Reads the stored list again, merges it with this run's sessions, and writes them.
    ///
    /// Call it only when protected data is available, or there is none to wait for, so an empty read means that
    /// nothing is stored. An undecodable list is left for this run's list to replace.
    private func endHeldWrites() {
        let (observer, mustWrite) = lock.withLock { () -> (NSObjectProtocol?, Bool) in
            guard isHoldingWrites else {
                return (nil, false)
            }

            if case let .read(stored) = Self.read(from: storage, forKey: storageKey) {
                storedSessions = Self.merge(stored: stored, current: storedSessions, startupCutoff: startupCutoff)
                purgeLocked()
                hasHeldWrite = true
            }

            isHoldingWrites = false

            let observer = protectedDataObserver
            protectedDataObserver = nil

            return (observer, hasHeldWrite && requestWriteLocked())
        }

        if let observer {
            notificationCenter.removeObserver(observer)
        }

        if mustWrite {
            writePendingLists()
        }
    }
}


extension SessionsModel {

    // MARK: - Storage utils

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
