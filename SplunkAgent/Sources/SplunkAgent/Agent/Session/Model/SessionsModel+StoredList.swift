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

/// Replaces a complete persisted session list.
protocol SessionHistoryWriter: Sendable {
    func updateSessions(_ sessions: [SessionItem], forKey key: String) throws
}


extension UserDefaultsStorage.ReadWriteAccess: SessionHistoryWriter {

    func updateSessions(_ sessions: [SessionItem], forKey key: String) throws {
        try update(sessions, forKey: key)
    }
}


extension SessionsModel {

    /// Uses the preference namespace configured on a general-purpose store.
    convenience init(
        named: String = "sessions",
        storage: UserDefaultsStorage,
        writer: (any SessionHistoryWriter)? = nil,
        notificationCenter: NotificationCenter = .default,
        protectedDataState: @escaping ProtectedDataStateReader = { ProtectedDataState.current() }
    ) {
        self.init(
            named: named,
            storage: storage.makeReadWriteAccess(),
            writer: writer,
            notificationCenter: notificationCenter,
            protectedDataState: protectedDataState
        )
    }

    // MARK: - Types

    /// The result of reading the stored session list.
    enum StoredList {
        case read([SessionItem])
        case nothingStored
        case undecodable

        var decodeFailed: Bool {
            if case .undecodable = self {
                return true
            }

            return false
        }
    }

    /// Recovery work that can invoke callbacks and must run after unlocking.
    struct RecoveryEffects {
        let observer: NSObjectProtocol?
        let mustWrite: Bool
        let decodeFailed: Bool
    }


    // MARK: - Reading and merging the stored list

    /// Reads and decodes the stored session list without invoking callbacks or logging.
    ///
    /// The whole array is stored under one key, so an undecodable value stays there until the next save
    /// replaces it.
    ///
    /// - Parameters:
    ///   - storage: The storage to read from.
    ///   - key: The key of the stored session list.
    ///
    /// - Returns: The stored sessions, or why there are none.
    static func read(from storage: UserDefaultsStorage.ReadWriteAccess, forKey key: String) -> StoredList {
        guard let data = storage.data(forKey: key) else {
            return .nothingStored
        }

        guard let sessions = try? JSONDecoder().decode([SessionItem].self, from: data) else {
            return .undecodable
        }

        return .read(sessions)
    }

    /// Closes the newest open record in persisted order and returns its ID.
    @discardableResult
    static func closePreviousSession(in sessions: inout [SessionItem], at timestamp: Date) -> String? {
        guard let index = sessions.lastIndex(where: { !($0.closed ?? false) }) else {
            return nil
        }

        sessions[index].close(at: timestamp)

        return sessions[index].id
    }

    /// The stored records, then this run's records that the stored list does not have.
    ///
    /// If history was recovered before session startup, that startup will close the open record.
    /// The retained current-run record takes precedence over an archived copy with the same ID.
    static func recoveredSessions(
        stored: [SessionItem],
        current: [SessionItem],
        startupCutoff: Date?,
        retaining latestHeldSessionID: String?
    ) -> [SessionItem] {
        var merged = stored

        if let startupCutoff {
            closePreviousSession(in: &merged, at: startupCutoff)
        }

        let storedIds = Set(stored.map(\.id))
        let retainedIndex = current.lastIndex { $0.id == latestHeldSessionID }
        let retainedID = retainedIndex.map { current[$0].id }

        if let retainedID {
            merged.removeAll { $0.id == retainedID }
        }

        for (index, session) in current.enumerated()
        where index == retainedIndex || (session.id != retainedID && !storedIds.contains(session.id)) {
            merged.append(session)
        }

        purge(&merged, retaining: retainedID)

        return merged
    }

    /// Applies the retention limit and capacity limit to a history array.
    static func purge(_ sessions: inout [SessionItem], retaining retainedID: String? = nil) {
        delete(before: Date() - maxDataLifetime, retaining: retainedID, in: &sessions)
        delete(exceedingOrder: maxDataCapacity, retaining: retainedID, in: &sessions)
    }

    static func delete(before timestamp: Date, retaining retainedID: String? = nil, in storedSessions: inout [SessionItem]) {
        storedSessions.removeAll { item in
            item.id != retainedID && item.start <= timestamp
        }
    }

    static func delete(exceedingOrder position: Int, retaining retainedID: String? = nil, in storedSessions: inout [SessionItem]) {
        guard storedSessions.count > position else {
            return
        }

        let orderedSessions = storedSessions.sorted { firstItem, secondItem in
            firstItem.start < secondItem.start
        }
        let firstUsedIndex = orderedSessions.count - position

        if position > 0, let retainedID, let retained = orderedSessions[..<firstUsedIndex].first(where: { $0.id == retainedID }) {
            storedSessions = [retained]
            storedSessions.append(contentsOf: orderedSessions.dropFirst(firstUsedIndex + 1))
        }
        else {
            storedSessions = Array(orderedSessions[firstUsedIndex...])
        }
    }
}
