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

extension SessionsModel {

    // MARK: - Types

    /// The result of reading the stored session list.
    enum StoredList {
        case read([SessionItem])
        case nothingStored
        case undecodable(Error)
    }


    // MARK: - Reading and merging the stored list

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
    static func read(from storage: KeyValueStorage, forKey key: String) -> StoredList {
        do {
            let sessions: [SessionItem]? = try storage.read(forKey: key)

            return sessions.map { .read($0) } ?? .nothingStored
        }
        catch {
            return .undecodable(error)
        }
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
    static func merge(stored: [SessionItem], current: [SessionItem], startupCutoff: Date?) -> [SessionItem] {
        var merged = stored

        if let startupCutoff {
            closePreviousSession(in: &merged, at: startupCutoff)
        }

        let storedIds = Set(stored.map(\.id))
        merged.append(contentsOf: current.filter { !storedIds.contains($0.id) })

        return merged
    }
}
