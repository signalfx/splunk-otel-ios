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

#if canImport(SplunkCrashReports)

    import Foundation
    import XCTest

    @testable import SplunkAgent
    @testable import SplunkCommon
    @_spi(SplunkInternal) @testable import SplunkCrashReports

    /// Checks that the crash reporter holds the session ID in the same main-thread turn that creates
    /// or rotates the session.
    ///
    /// PLCrashReporter writes `customData` into the report at the moment of the crash, so whatever
    /// `crashReporter.customData` holds right after the session is created is what a crash in that
    /// turn records. A report with no session ID is dropped at the next launch (`CrashReports.send`).
    final class CrashCacheTimingTests: XCTestCase {

        private let sessionIdKey = CrashReportCustomDataKeys.sessionId.rawValue


        // MARK: - Compatibility mode

        /// Mirrors `SplunkRum.init`: `activate()` creates the session, then `customizeCrashReports()`
        /// registers the transition observer and calls `refreshCachedSessionId()` once.
        func testCompatInstallCachesIdBeforeReturn() throws {
            let session = makeSession(allowBackgroundSessionCreation: true, notificationCenter: NotificationCenter())
            session.activate()
            let sessionId = try XCTUnwrap(session.currentSessionId, "Compatibility mode creates the session at activation")

            let crashReports = makeCrashReports(for: session)
            let observer = SplunkRum.observeSessionTransitions(for: crashReports)
            addTeardownBlock {
                NotificationCenter.default.removeObserver(observer)
            }
            crashReports.refreshCachedSessionId()

            // Still the installing main-thread turn, for example the rest of didFinishLaunching.
            XCTAssertEqual(
                cachedSessionId(in: crashReports),
                sessionId,
                "A session exists, but the crash cache has no session ID until the main queue drains; a crash now is dropped at the next launch"
            )
        }

        /// A rotation posts `.rotated`; a crash right after it must record the new session.
        func testRotationCachesNewIdSameTurn() throws {
            let session = makeSession(allowBackgroundSessionCreation: true, notificationCenter: .default)
            session.activate()
            let previousId = try XCTUnwrap(session.currentSessionId)

            let crashReports = makeCrashReports(for: session)
            let observer = SplunkRum.observeSessionTransitions(for: crashReports)
            addTeardownBlock {
                NotificationCenter.default.removeObserver(observer)
            }
            crashReports.refreshCachedSessionId()
            XCTAssertEqual(cachedSessionId(in: crashReports), previousId)

            session.rotateSession()
            let currentId = try XCTUnwrap(session.currentSessionId)
            XCTAssertNotEqual(currentId, previousId)

            XCTAssertEqual(
                cachedSessionId(in: crashReports),
                currentId,
                "Right after the rotation the crash cache still holds the previous session ID; a crash now is reported under it"
            )
        }


        // MARK: - Foreground-aware mode

        /// Mirrors the first `didBecomeActiveNotification`: the agent's observer creates the session and
        /// posts `.created`, whose observer refreshes the crash cache.
        func testForegroundAwareCreationCachesIdSameTurn() throws {
            let session = makeSession(allowBackgroundSessionCreation: false, notificationCenter: .default)
            let crashReports = makeCrashReports(for: session)
            let observer = SplunkRum.observeSessionTransitions(for: crashReports)
            addTeardownBlock {
                NotificationCenter.default.removeObserver(observer)
            }

            // Installed before the app became active: no session, and the cache holds no session ID.
            session.activate()
            XCTAssertNil(session.currentSessionId)
            crashReports.refreshCachedSessionId()
            XCTAssertNotNil(customData(from: crashReports))
            XCTAssertNil(cachedSessionId(in: crashReports))

            // The agent's didBecomeActive observer runs; later observers run in the same turn.
            session.applicationDidBecomeActive()
            let sessionId = try XCTUnwrap(session.currentSessionId, "The first didBecomeActive creates the session")

            XCTAssertEqual(
                cachedSessionId(in: crashReports),
                sessionId,
                "The session was created in this turn, but the crash cache has no session ID yet; "
                    + "a crash in a later didBecomeActive observer is dropped at the next launch"
            )
        }


        // MARK: - Helpers

        private func makeSession(allowBackgroundSessionCreation: Bool, notificationCenter: NotificationCenter) -> DefaultSession {
            let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: UUID().uuidString)

            return DefaultSession(
                sessionsModel: SessionsModel(storage: storage),
                allowBackgroundSessionCreation: allowBackgroundSessionCreation,
                notificationCenter: notificationCenter,
                applicationActivity: { .inactive },
                scheduleDeadline: { _, _ in nil }
            )
        }

        private func makeCrashReports(for session: DefaultSession) -> CrashReports {
            let crashReports = CrashReports()
            crashReports.configureCrashReporter()

            // Stands in for `initializeCrashReporter()`, which would enable a real crash handler.
            crashReports.isCrashReportingEnabled = true
            let sharedState = SessionBackedSharedState(session: session)
            crashReports.sharedState = sharedState

            // `CrashReports.sharedState` is unowned; keep the state alive for the whole test.
            addTeardownBlock {
                withExtendedLifetime(sharedState) {}
            }

            return crashReports
        }

        /// The session ID PLCrashReporter would write into a report now, or `nil`.
        private func cachedSessionId(in crashReports: CrashReports) -> String? {
            customData(from: crashReports)?[sessionIdKey]
        }

        private func customData(from crashReports: CrashReports) -> [String: String]? {
            guard let data = crashReports.crashReporter?.customData else {
                return nil
            }

            return try? NSKeyedUnarchiver.unarchivedObject(
                ofClasses: [NSDictionary.self, NSString.self],
                from: data
            ) as? [String: String]
        }
    }


    // MARK: - Test Support

    /// Reads the session ID from a real `DefaultSession`, as `DefaultSharedState` does.
    ///
    /// `@unchecked Sendable`: it stores only constants, and the `DefaultSession` it reads guards its
    /// state on its access queue. Under Swift 6, a `Sendable` `DefaultSession` would remove the
    /// escape hatch.
    private final class SessionBackedSharedState: AgentSharedState, @unchecked Sendable {
        private let session: DefaultSession
        let agentVersion = "test"

        init(session: DefaultSession) {
            self.session = session
        }

        var sessionId: String {
            session.currentSessionId ?? ""
        }

        func applicationState(for _: Date) -> String? {
            nil
        }
    }

#endif
