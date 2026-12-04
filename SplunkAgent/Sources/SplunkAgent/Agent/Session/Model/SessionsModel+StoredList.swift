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

    /// The stored records, then this run's records that the stored list does not have.
    ///
    /// This run could not close the newest stored record at its start, so the merge closes it if it is open.
    static func merge(stored: [SessionItem], current: [SessionItem]) -> [SessionItem] {
        var merged = stored

        if let lastIndex = merged.indices.last, !(merged[lastIndex].closed ?? false) {
            merged[lastIndex].closed = true
        }

        let storedIds = Set(stored.map(\.id))
        merged.append(contentsOf: current.filter { !storedIds.contains($0.id) })

        return merged
    }
}
