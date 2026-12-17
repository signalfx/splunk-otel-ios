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

import SplunkCommon

@testable import SplunkAgent

final class UserDefaultsStorageTestBuilder {

    // MARK: - Static constants

    static let defaultKey = "sessions"


    // MARK: - Basic builds

    static func buildCleanStorage(named: String) -> UserDefaultsStorage {
        let keysPrefix = "\(PackageIdentifier.default).\(named)."

        // Clean storage before test run
        UserDefaultsUtils.cleanItem(prefix: keysPrefix, key: defaultKey)

        let storage = UserDefaultsStorage()
        storage.keysPrefix = keysPrefix

        return storage
    }

    /// Builds clean storage that holds the given sessions under the default key, as an earlier launch stored them.
    static func buildCleanStorage(named: String, storing sessions: [SessionItem]) throws -> UserDefaultsStorage {
        let storage = buildCleanStorage(named: named)
        try storage.update(sessions, forKey: defaultKey)

        return storage
    }
}
