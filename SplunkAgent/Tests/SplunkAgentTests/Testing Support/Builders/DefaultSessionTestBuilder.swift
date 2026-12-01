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

@testable import SplunkAgent

final class DefaultSessionTestBuilder {

    // MARK: - Basic builds

    static func build(named: String) throws -> DefaultSession {
        // Build session with preconfigured storage
        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: named)
        let sessionModel = SessionsModel(storage: storage)
        return DefaultSession(sessionsModel: sessionModel)
    }

    /// Builds a session over storage that holds the given sessions, as at a launch after they were stored.
    ///
    /// At creation the session closes the newest stored session and starts the current one.
    static func build(named: String, storedSessions: [SessionItem]) throws -> DefaultSession {
        let storage = try UserDefaultsStorageTestBuilder.buildCleanStorage(named: named, storing: storedSessions)
        let sessionModel = SessionsModel(storage: storage)
        return DefaultSession(sessionsModel: sessionModel)
    }
}
