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
    /// The internal transition notification, whose observer refreshes the crash cache, is posted
    /// before `sessionDidResetNotification`. So every did-reset observer, the app's included, runs
    /// after the cache holds the new value. PLCrashReporter writes `customData` at the moment of the
    /// crash, so a crash there records the new session.
    final class CrashCacheDidResetObserverTests: XCTestCase {

        private typealias SeenValues = LockedValue<(current: String?, cached: String?)>


        // MARK: - Tests

        /// Inside a did-reset observer of a rotation the new session is current, and a crash would be
        /// reported under it.
        func testDidResetObserverSeesNewIdInCrashCache() throws {
            let session = makeSession(allowBackgroundSessionCreation: true)
            session.activate()
            let previousId = try XCTUnwrap(session.currentSessionId)

            let sharedState = DidResetSessionSharedState(session: session)
            let crashReports = makeCrashReports(sharedState: sharedState)
            let transitionObserver = SplunkRum.observeSessionTransitions(for: crashReports)
            defer { NotificationCenter.default.removeObserver(transitionObserver) }
            crashReports.refreshCachedSessionId()
            XCTAssertEqual(cachedSessionId(in: crashReports), previousId)

            let (seen, didResetObserver) = observeDidReset(of: sharedState, crashReports: crashReports)
            defer { NotificationCenter.default.removeObserver(didResetObserver) }
            session.rotateSession()

            let currentId = try XCTUnwrap(session.currentSessionId)
            XCTAssertNotEqual(currentId, previousId)
            XCTAssertEqual(seen.value.current, currentId, "The did-reset observer ran with the new session current")
            XCTAssertEqual(seen.value.cached, currentId, "Inside a did-reset observer the crash cache holds the new session")
        }

        /// Inside a did-reset observer of the first session's creation the session exists, and a crash
        /// there records its ID.
        func testDidResetObserverFirstSessionInCrashCache() throws {
            let session = makeSession(allowBackgroundSessionCreation: false)
            let sharedState = DidResetSessionSharedState(session: session)
            let crashReports = makeCrashReports(sharedState: sharedState)
            let transitionObserver = SplunkRum.observeSessionTransitions(for: crashReports)
            defer { NotificationCenter.default.removeObserver(transitionObserver) }

            // Installed before the app became active: no session yet.
            session.activate()
            crashReports.refreshCachedSessionId()
            XCTAssertNil(cachedSessionId(in: crashReports))

            let (seen, didResetObserver) = observeDidReset(of: sharedState, crashReports: crashReports)
            defer { NotificationCenter.default.removeObserver(didResetObserver) }
            session.applicationDidBecomeActive()

            let sessionId = try XCTUnwrap(session.currentSessionId)
            XCTAssertEqual(seen.value.current, sessionId, "The did-reset observer ran with the first session current")
            XCTAssertEqual(seen.value.cached, sessionId, "Inside a did-reset observer the crash cache holds the first session")
        }

        /// Control: once the did-reset observers have run, the crash cache holds the new session.
        func testCrashCacheHoldsNewSessionAfterRotation() {
            let session = makeSession(allowBackgroundSessionCreation: true)
            session.activate()

            let sharedState = DidResetSessionSharedState(session: session)
            let crashReports = makeCrashReports(sharedState: sharedState)
            let transitionObserver = SplunkRum.observeSessionTransitions(for: crashReports)
            defer { NotificationCenter.default.removeObserver(transitionObserver) }
            crashReports.refreshCachedSessionId()

            session.rotateSession()

            XCTAssertEqual(cachedSessionId(in: crashReports), session.currentSessionId)
        }


        // MARK: - Helpers

        /// Registers a did-reset observer after the crash observer, as an app would after install.
        private func observeDidReset(
            of sharedState: DidResetSessionSharedState,
            crashReports: CrashReports
        ) -> (SeenValues, any NSObjectProtocol) {
            let seen = SeenValues((current: nil, cached: nil))
            let reporter = crashReports.reporter
            let observer = NotificationCenter.default.addObserver(
                forName: DefaultSession.sessionDidResetNotification,
                object: nil,
                queue: nil
            ) { notification in
                let currentId = sharedState.sessionId
                guard !currentId.isEmpty, notification.object as? String == currentId else {
                    return
                }

                seen.value = (current: currentId, cached: Self.cachedSessionId(from: reporter.customData))
            }

            return (seen, observer)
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

        private func makeCrashReports(sharedState: DidResetSessionSharedState) -> CrashReports {
            let crashReports = CrashReports()
            crashReports.configureCrashReporter()

            // Stands in for `initializeCrashReporter()`, which would enable a real crash handler.
            crashReports.isCrashReportingEnabled = true
            crashReports.sharedState = sharedState

            // `CrashReports.sharedState` is unowned; keep the state alive for the whole test.
            addTeardownBlock {
                withExtendedLifetime(sharedState) {}
            }

            return crashReports
        }

        private func cachedSessionId(in crashReports: CrashReports) -> String? {
            Self.cachedSessionId(from: crashReports.reporter.customData)
        }

        /// The session ID PLCrashReporter would write into a report now, or `nil`.
        private static func cachedSessionId(from data: Data?) -> String? {
            guard let data else {
                return nil
            }

            let dictionary =
                try? NSKeyedUnarchiver.unarchivedObject(
                    ofClasses: [NSDictionary.self, NSString.self],
                    from: data
                ) as? [String: String]

            return dictionary?[CrashReportCustomDataKeys.sessionId.rawValue]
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
