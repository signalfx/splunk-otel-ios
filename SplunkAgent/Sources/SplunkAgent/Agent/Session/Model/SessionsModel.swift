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
/// `lock` guards the list, recovery and write state, read failure, and observer token once initialized.
/// Recovery reads and merges history under one lock. Storage writes and observer removal run outside it.
/// `UserDefaults.set` can synchronously notify observers that read the history.
///
/// For checked `Sendable`, put the mutable fields in one `Synchronization.Mutex` when deployment
/// targets support it. Preserve the single-writer handoff and take and clear the non-Sendable
/// observer token under the lock before removing it. The reader and writer are already `Sendable`.
final class SessionsModel: @unchecked Sendable {

    // MARK: - Static constants

    /// Maximum number of managed sessions.
    static let maxDataCapacity: Int = 100

    /// Maximum lifetime of managed records.
    ///
    /// The value corresponds to 31 days.
    static let maxDataLifetime: TimeInterval = 2_678_400


    // MARK: - Private

    private let storage: UserDefaultsStorage.ReadWriteAccess
    private let writer: any SessionHistoryWriter
    let storageKey: String

    /// Guards the session list, the held-write state and the write state.
    private let lock = NSLock()

    /// The session list, read and written only under ``lock``.
    private var storedSessions: [SessionItem]

    /// This run's startup time, also used if the prior sessions become readable later.
    private var startupCutoff: Date?

    /// Holds writes until the protected-data read and the merge are both complete.
    private var isHoldingWrites = false

    /// Whether a write was asked for while writes were held.
    private var hasHeldWrite = false

    /// The most recently appended session while prior history was unavailable.
    private var latestHeldSessionID: String?

    /// Whether the list changed since a writer last took it to write.
    private var hasPendingWrite = false

    /// Whether a thread is writing the list; that thread also writes the lists asked for meanwhile.
    private var isWriting = false

    private let notificationCenter: NotificationCenter
    private let protectedDataState: ProtectedDataStateReader
    private var protectedDataObserver: NSObjectProtocol?


    // MARK: - Public

    /// A snapshot of all available sessions in this instance.
    var sessions: [SessionItem] {
        lock.withLock { storedSessions }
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
    private var readFailure: Error?


    // MARK: - Initialization

    /// Initializes a new instance that manages sessions.
    ///
    /// - Parameters:
    ///   - named: The `String` with name of this session list.
    ///   - storage: The preferences used to read history and, by default, persist it.
    ///   - writer: An optional replacement for writing history.
    ///   - notificationCenter: The center that posts `protectedDataDidBecomeAvailableNotification`.
    ///   - protectedDataState: Reads whether protected data is available on the main thread.
    init(
        named: String = "sessions",
        storage: UserDefaultsStorage.ReadWriteAccess = UserDefaultsStorage.ReadWriteAccess(),
        writer: (any SessionHistoryWriter)? = nil,
        notificationCenter: NotificationCenter = .default,
        protectedDataState: @escaping ProtectedDataStateReader = { ProtectedDataState.current() }
    ) {
        storageKey = named
        self.storage = storage
        self.writer = writer ?? storage
        self.notificationCenter = notificationCenter
        self.protectedDataState = protectedDataState

        let storedList = Self.read(from: storage, forKey: named)

        switch storedList {
        case let .read(sessions):
            storedSessions = sessions
            didReadStoredSessions = true

        case .nothingStored:
            storedSessions = []
            didReadStoredSessions = false
            holdWritesUntilStorageIsReadable()

        case .undecodable:
            // The stored value is there but never decodes, so the next save replaces it
            storedSessions = []
            didReadStoredSessions = false
            readFailure = KeyValueStorageError.storedTypeMismatch
            storage.logDecodeFailure(forKey: named, as: [SessionItem].self)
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

            if isHoldingWrites {
                latestHeldSessionID = session.id
            }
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
            Self.purge(&storedSessions)
        }
    }

    /// Returns ``readFailure`` and clears it, so the error is reported only once.
    func takeReadFailure() -> Error? {
        lock.withLock {
            defer { readFailure = nil }

            return readFailure
        }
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
            let observer = notificationCenter.addObserver(
                forName: UIApplication.protectedDataDidBecomeAvailableNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.checkProtectedData(isRetry: false)
            }

            let retained = lock.withLock {
                guard isHoldingWrites else {
                    return false
                }

                protectedDataObserver = observer
                return true
            }

            if !retained {
                notificationCenter.removeObserver(observer)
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
            DispatchQueue.main.async { @MainActor [weak self] in
                self?.checkProtectedDataOnMain(isRetry: isRetry)
            }

            return
        }

        #if compiler(>=6.0)
            MainActor.assumeIsolated {
                checkProtectedDataOnMain(isRetry: isRetry)
            }
        #else
            // Swift 5.9 cannot call MainActor.assumeIsolated at the package's deployment floor.
            checkProtectedDataOnMain(isRetry: isRetry)
        #endif
    }

    #if compiler(>=6.0)
        @MainActor
    #endif
    private func checkProtectedDataOnMain(isRetry: Bool) {
        guard lock.withLock({ isHoldingWrites }) else {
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
            DispatchQueue.main.async { @MainActor [weak self] in
                self?.checkProtectedDataOnMain(isRetry: true)
            }
        }
    }

    /// Reads the stored list again, merges it with this run's sessions, and writes them.
    ///
    /// Call it only when protected data is available, or there is none to wait for, so an empty read means that
    /// nothing is stored. An undecodable list is left for this run's list to replace.
    private func endHeldWrites() {
        let effects = lock.withLock { () -> RecoveryEffects in
            guard isHoldingWrites else {
                return RecoveryEffects(observer: nil, mustWrite: false, decodeFailed: false)
            }

            // A timestamp lookup waits for the merged snapshot once the reread starts.
            let storedList = Self.read(from: storage, forKey: storageKey)
            if case let .read(stored) = storedList {
                storedSessions = Self.recoveredSessions(
                    stored: stored,
                    current: storedSessions,
                    startupCutoff: startupCutoff,
                    retaining: latestHeldSessionID
                )
                hasHeldWrite = true
            }

            isHoldingWrites = false
            latestHeldSessionID = nil

            let observer = protectedDataObserver
            protectedDataObserver = nil

            return RecoveryEffects(observer: observer, mustWrite: hasHeldWrite && requestWriteLocked(), decodeFailed: storedList.decodeFailed)
        }

        if let observer = effects.observer {
            notificationCenter.removeObserver(observer)
        }

        if effects.decodeFailed {
            storage.logDecodeFailure(forKey: storageKey, as: [SessionItem].self)
        }

        if effects.mustWrite {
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
            try? writer.updateSessions(list, forKey: storageKey)
        }
    }
}
