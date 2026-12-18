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
    @_spi(SplunkInternal) @testable import SplunkCrashReports

    /// Checks the session ID a crash would record while app code observes a session change.
    ///
    /// The cache already holds the committed session when the public did-reset observer runs.
    /// PLCrashReporter reads that cached ID at the moment of a crash.
    final class CrashCacheDidResetObserverTests: XCTestCase {

        private typealias SeenValues = LockedValue<(current: String?, cached: String?)>


        // MARK: - Tests

        /// Inside a did-reset observer of a rotation the new session is current, and a crash would be
        /// reported under it.
        func testDidResetSeesRotatedId() throws {
            let session = makeCrashCacheSession(allowBackgroundSessionCreation: true)
            session.activate()
            let previousId = try XCTUnwrap(session.currentSessionId)

            let sharedState = SessionBackedSharedState(session: session)
            defer { withExtendedLifetime(sharedState) {} }
            let crashReports = makeCrashCacheReporter(sharedState: sharedState)
            session.setCrashSessionIdPublisher(crashReports.makeSessionIdPublisher())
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
        func testDidResetSeesFirstId() throws {
            let session = makeCrashCacheSession(allowBackgroundSessionCreation: false)
            let sharedState = SessionBackedSharedState(session: session)
            defer { withExtendedLifetime(sharedState) {} }
            let crashReports = makeCrashCacheReporter(sharedState: sharedState)
            session.setCrashSessionIdPublisher(crashReports.makeSessionIdPublisher())

            // Installed before the app became active: no session yet.
            session.activate()
            XCTAssertNil(cachedSessionId(in: crashReports))

            let (seen, didResetObserver) = observeDidReset(of: sharedState, crashReports: crashReports)
            defer { NotificationCenter.default.removeObserver(didResetObserver) }
            session.applicationDidBecomeActive()

            let sessionId = try XCTUnwrap(session.currentSessionId)
            XCTAssertEqual(seen.value.current, sessionId, "The did-reset observer ran with the first session current")
            XCTAssertEqual(seen.value.cached, sessionId, "Inside a did-reset observer the crash cache holds the first session")
        }


        // MARK: - Helpers

        /// Registers a did-reset observer after binding the crash cache, as an app would after install.
        private func observeDidReset(
            of sharedState: SessionBackedSharedState,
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

                seen.value = (current: currentId, cached: cachedSessionId(from: reporter.customData))
            }

            return (seen, observer)
        }
    }

#endif
