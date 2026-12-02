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

    /// Checks the session ID a crash would record while app code observes a session change.
    ///
    /// `sessionDidResetNotification` is posted before the internal transition notification whose
    /// observer refreshes the crash cache, so every did-reset observer, the app's included, runs while
    /// the cache still holds the previous value. PLCrashReporter writes `customData` at the moment of
    /// the crash, so a crash there records that value.
    ///
    /// This window is known and accepted. A crash inside a did-reset observer needs app code that
    /// crashes at that moment, and closing the window needs a crash-cache hook that the session calls
    /// before it posts did-reset. The two tests that show the window run their assertion inside
    /// `XCTExpectFailure`. When the window is closed, they report an unexpected pass: remove the
    /// `XCTExpectFailure` calls then. The control test stays as it is.
    final class CrashCacheDidResetObserverTests: XCTestCase {

        private let sessionIdKey = CrashReportCustomDataKeys.sessionId.rawValue


        // MARK: - Tests

        /// Inside a did-reset observer of a rotation the new session is current, but a crash would be
        /// reported under the previous one.
        func testDidResetObserverSeesNewIdInCrashCache() throws {
            let session = makeSession(allowBackgroundSessionCreation: true)
            session.activate()
            let previousId = try XCTUnwrap(session.currentSessionId)

            let crashReports = makeCrashReports(for: session)
            observeTransitions(for: crashReports)
            crashReports.refreshCachedSessionId()
            XCTAssertEqual(cachedSessionId(in: crashReports), previousId)

            let seen = observeDidReset(of: session, crashReports: crashReports)
            session.rotateSession()

            let currentId = try XCTUnwrap(session.currentSessionId)
            XCTAssertNotEqual(currentId, previousId)
            XCTAssertEqual(seen.current, currentId, "The did-reset observer ran with the new session current")
            XCTExpectFailure("Did-reset observers run before the crash cache update") {
                XCTAssertEqual(
                    seen.cached,
                    currentId,
                    "Inside a did-reset observer the crash cache still holds the previous session; a crash there is reported under it"
                )
            }
        }

        /// Inside a did-reset observer of the first session's creation the session exists, but a crash
        /// there records no session ID and is dropped at the next launch.
        func testDidResetObserverFirstSessionInCrashCache() throws {
            let session = makeSession(allowBackgroundSessionCreation: false)
            let crashReports = makeCrashReports(for: session)
            observeTransitions(for: crashReports)

            // Installed before the app became active: no session yet.
            session.activate()
            crashReports.refreshCachedSessionId()
            XCTAssertNil(cachedSessionId(in: crashReports))

            let seen = observeDidReset(of: session, crashReports: crashReports)
            session.applicationDidBecomeActive()

            let sessionId = try XCTUnwrap(session.currentSessionId)
            XCTAssertEqual(seen.current, sessionId, "The did-reset observer ran with the first session current")
            XCTExpectFailure("Did-reset observers run before the crash cache update") {
                XCTAssertEqual(
                    seen.cached,
                    sessionId,
                    "Inside a did-reset observer of the first session the crash cache has no session ID; a crash there is dropped"
                )
            }
        }

        /// Control: once the did-reset observers have run, the crash cache holds the new session.
        func testCrashCacheHoldsNewSessionAfterRotation() {
            let session = makeSession(allowBackgroundSessionCreation: true)
            session.activate()

            let crashReports = makeCrashReports(for: session)
            observeTransitions(for: crashReports)
            crashReports.refreshCachedSessionId()

            session.rotateSession()

            XCTAssertEqual(cachedSessionId(in: crashReports), session.currentSessionId)
        }


        // MARK: - Helpers

        /// The values one did-reset observer saw when it ran.
        private final class SeenValues {
            var current: String?
            var cached: String?
        }

        /// Registers a did-reset observer after the crash observer, as an app would after install.
        private func observeDidReset(of session: DefaultSession, crashReports: CrashReports) -> SeenValues {
            let seen = SeenValues()
            let observer = NotificationCenter.default.addObserver(
                forName: DefaultSession.sessionDidResetNotification,
                object: nil,
                queue: nil
            ) { [weak self] notification in
                guard let self, notification.object as? String == session.currentSessionId else {
                    return
                }

                seen.current = session.currentSessionId
                seen.cached = cachedSessionId(in: crashReports)
            }

            addTeardownBlock {
                NotificationCenter.default.removeObserver(observer)
            }

            return seen
        }

        private func observeTransitions(for crashReports: CrashReports) {
            let observer = SplunkRum.observeSessionTransitions(for: crashReports)

            addTeardownBlock {
                NotificationCenter.default.removeObserver(observer)
            }
        }

        private func makeSession(allowBackgroundSessionCreation: Bool) -> DefaultSession {
            let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: UUID().uuidString)

            return DefaultSession(
                sessionsModel: SessionsModel(storage: storage),
                allowBackgroundSessionCreation: allowBackgroundSessionCreation,
                notificationCenter: .default,
                applicationActivity: { .inactive },
                scheduleDeadline: { _, _ in nil }
            )
        }

        private func makeCrashReports(for session: DefaultSession) -> CrashReports {
            let crashReports = CrashReports()
            crashReports.configureCrashReporter()

            // Stands in for `initializeCrashReporter()`, which would enable a real crash handler.
            crashReports.isCrashReportingEnabled = true
            let sharedState = DidResetSessionSharedState(session: session)
            crashReports.sharedState = sharedState

            // `CrashReports.sharedState` is unowned; keep the state alive for the whole test.
            addTeardownBlock {
                withExtendedLifetime(sharedState) {}
            }

            return crashReports
        }

        /// The session ID PLCrashReporter would write into a report now, or `nil`.
        private func cachedSessionId(in crashReports: CrashReports) -> String? {
            guard let data = crashReports.crashReporter?.customData else {
                return nil
            }

            let dictionary =
                try? NSKeyedUnarchiver.unarchivedObject(
                    ofClasses: [NSDictionary.self, NSString.self],
                    from: data
                ) as? [String: String]

            return dictionary?[sessionIdKey]
        }
    }


    // MARK: - Test Support

    /// Reads the session ID from a real `DefaultSession`, as `DefaultSharedState` does.
    ///
    /// `@unchecked Sendable`: it stores only constants, and the `DefaultSession` it reads guards its
    /// state on its access queue. Under Swift 6, a `Sendable` `DefaultSession` would remove the
    /// escape hatch.
    private final class DidResetSessionSharedState: AgentSharedState, @unchecked Sendable {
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
