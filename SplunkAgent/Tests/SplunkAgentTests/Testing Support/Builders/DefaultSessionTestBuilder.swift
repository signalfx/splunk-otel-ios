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
import SplunkCommon

@testable import SplunkAgent

final class DefaultSessionTestBuilder {

    // MARK: - Basic builds

    /// Builds a session with clean storage.
    ///
    /// - Parameters:
    ///   - named: The name of the test, which keys the session's storage.
    ///   - startsRefreshing: Whether the session starts refreshing, as `SplunkRum.install` makes it do.
    ///   - logPoolName: The log pool of the session's logger, the agent's pool unless a test gives its own.
    ///
    /// - Returns: The new session.
    ///
    /// - Throws: Nothing at present; the signature keeps existing call sites unchanged.
    static func build(
        named: String,
        startsRefreshing: Bool = true,
        logPoolName: String = PackageIdentifier.instance()
    ) throws -> DefaultSession {
        // Build session with preconfigured storage
        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: named)
        let sessionModel = SessionsModel(storage: storage)
        let session = DefaultSession(sessionsModel: sessionModel, logPoolName: logPoolName)

        if startsRefreshing {
            session.startRefreshing()
        }

        return session
    }

    /// Builds a session that observes lifecycle notifications on `notificationCenter` and reads the
    /// application state from `applicationActivity`.
    ///
    /// The session starts refreshing, as `SplunkRum.install` makes it do, and its refresh timer is then
    /// suspended, so the session changes only through the notifications a test posts.
    static func build(
        named: String,
        notificationCenter: NotificationCenter,
        applicationActivity: @escaping () -> ApplicationActivity
    ) -> DefaultSession {
        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: named)
        let sessionModel = SessionsModel(storage: storage)

        let session = DefaultSession(
            sessionsModel: sessionModel,
            notificationCenter: notificationCenter,
            applicationActivity: applicationActivity
        )
        session.startRefreshing()
        session.refreshJob?.suspend()

        return session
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
