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
    /// The session sees an active app, so activation on the main thread creates it at once. It makes no
    /// deadline calls.
    ///
    /// - Parameters:
    ///   - named: The name of the test, which keys the session's storage.
    ///   - logPoolName: The log pool of the session's logger, the agent's pool unless a test gives its own.
    ///
    /// - Returns: The new session.
    ///
    /// - Throws: Nothing at present; the signature keeps existing call sites unchanged.
    static func build(named: String, logPoolName: String = PackageIdentifier.instance()) throws -> DefaultSession {
        // Build session with preconfigured storage
        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: named)
        let sessionModel = SessionsModel(storage: storage)

        return activeSession(over: sessionModel, logPoolName: logPoolName)
    }

    /// Builds a session over storage that holds the given sessions, as at a launch after they were stored.
    ///
    /// At creation the session closes the newest stored session; activation then starts the current one,
    /// as in ``build(named:)``.
    static func build(named: String, storedSessions: [SessionItem]) throws -> DefaultSession {
        let storage = try UserDefaultsStorageTestBuilder.buildCleanStorage(named: named, storing: storedSessions)
        let sessionModel = SessionsModel(storage: storage)

        return activeSession(over: sessionModel)
    }

    /// Builds a compatibility-mode session, as `SplunkRum.install` creates it with the default
    /// `allowBackgroundSessionCreation` (`true`), on an active app.
    ///
    /// With `waitsForInstall`, the first session's notifications wait for
    /// `releaseInitialSessionNotification()` and its refreshes for `startRefreshing()`, as before `install`
    /// ends. Without it, both happen at once. Deadline calls run on the main queue, as in an app.
    static func buildCompatibility(named: String, waitsForInstall: Bool = false) -> DefaultSession {
        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: named)
        let session = DefaultSession(
            sessionsModel: SessionsModel(storage: storage),
            allowBackgroundSessionCreation: true,
            applicationActivity: { .active }
        )
        session.activate(waitsForInstall: waitsForInstall)

        return session
    }

    /// Builds a compatibility-mode session on an active app that reads the time from `clock` and observes
    /// lifecycle notifications on `notificationCenter`.
    ///
    /// The session is activated as in ``buildCompatibility(named:waitsForInstall:)`` with `waitsForInstall`, so a
    /// test calls `startRefreshing()`. It makes no deadline calls, so wall-clock time and the notifications of
    /// other tests change nothing.
    static func buildCompatibility(
        named: String,
        clock: @escaping () -> Date,
        notificationCenter: NotificationCenter
    ) -> DefaultSession {
        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: named)
        let session = DefaultSession(
            sessionsModel: SessionsModel(storage: storage),
            allowBackgroundSessionCreation: true,
            clock: clock,
            notificationCenter: notificationCenter,
            applicationActivity: { .active },
            scheduleDeadline: { _, _ in nil }
        )
        session.activate(waitsForInstall: true)

        return session
    }

    /// Builds a compatibility-mode session that observes lifecycle notifications on `notificationCenter` and
    /// reads the application state from `applicationActivity`.
    ///
    /// The session is not activated yet: a test calls `activate()`, which creates the session and starts its
    /// state check, as `SplunkRum` does during installation. It makes no deadline calls, so the session
    /// changes only through the notifications a test posts.
    static func build(
        named: String,
        notificationCenter: NotificationCenter,
        applicationActivity: @escaping () -> ApplicationActivity
    ) -> DefaultSession {
        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: named)
        let sessionModel = SessionsModel(storage: storage)

        return DefaultSession(
            sessionsModel: sessionModel,
            allowBackgroundSessionCreation: true,
            notificationCenter: notificationCenter,
            applicationActivity: applicationActivity,
            scheduleDeadline: { _, _ in nil }
        )
    }


    /// Activates a session from ``build(named:notificationCenter:applicationActivity:)`` as `SplunkRum.install` does.
    ///
    /// `activate` creates the session and starts its state check, then refreshes start. The first session's
    /// notifications and its held start are discarded, so a test sees only the changes that its own
    /// notifications cause.
    static func activateDiscardingCreation(_ session: DefaultSession) {
        session.activate(waitsForInstall: true)
        session.dropInitialSessionNotification()
        session.synchronized {
            session.pendingSessionStarts.removeAll()
        }
        session.startRefreshing()
    }


    // MARK: - Private

    private static func activeSession(
        over sessionModel: SessionsModel,
        logPoolName: String = PackageIdentifier.instance()
    ) -> DefaultSession {
        // The session sees an active app, so activation on the main thread creates it at once
        let session = DefaultSession(
            sessionsModel: sessionModel,
            logPoolName: logPoolName,
            applicationActivity: { .active },
            scheduleDeadline: { _, _ in nil }
        )
        session.activate()

        return session
    }
}
