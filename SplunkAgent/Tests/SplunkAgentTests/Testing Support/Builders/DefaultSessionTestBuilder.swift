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

@testable import SplunkAgent

final class DefaultSessionTestBuilder {

    // MARK: - Basic builds

    static func build(named: String) throws -> DefaultSession {
        // Build session with preconfigured storage
        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: named)
        let sessionModel = SessionsModel(storage: storage)
        return DefaultSession(sessionsModel: sessionModel)
    }

    /// Builds a session that observes lifecycle notifications on `notificationCenter` and reads the
    /// application state from `applicationActivity`.
    ///
    /// Its refresh timer is suspended, so the session changes only through the notifications a test posts.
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
        session.refreshJob?.suspend()

        return session
    }
}
