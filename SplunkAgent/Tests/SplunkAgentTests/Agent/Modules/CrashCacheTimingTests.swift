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

    /// Checks that the crash reporter holds the session ID in the same main-thread turn that creates
    /// or rotates the session.
    ///
    /// PLCrashReporter writes `customData` into the report at the moment of the crash, so whatever
    /// `crashReporter.customData` holds right after the session is created is what a crash in that
    /// turn records. A report with no session ID is dropped at the next launch (`CrashReports.send`).
    final class CrashCacheTimingTests: XCTestCase {

        // MARK: - Compatibility mode

        /// Mirrors installation, which binds crash reporting after compatibility mode creates a session.
        func testInstallCachesIdBeforeReturn() throws {
            let session = makeCrashCacheSession(allowBackgroundSessionCreation: true, notificationCenter: NotificationCenter())
            session.activate()
            let sessionId = try XCTUnwrap(session.currentSessionId, "Compatibility mode creates the session at activation")

            let sharedState = SessionBackedSharedState(session: session)
            defer { withExtendedLifetime(sharedState) {} }
            let crashReports = makeCrashCacheReporter(sharedState: sharedState)
            session.setCrashSessionIdPublisher(crashReports.makeSessionIdPublisher())

            // Still the installing main-thread turn, for example the rest of didFinishLaunching.
            XCTAssertEqual(
                cachedSessionId(in: crashReports),
                sessionId,
                "A session exists, but the crash cache has no session ID until the main queue drains; a crash now is dropped at the next launch"
            )
        }

        /// A rotation posts `.rotated`; a crash right after it must record the new session.
        func testRotationCachesIdSameTurn() throws {
            let session = makeCrashCacheSession(allowBackgroundSessionCreation: true)
            session.activate()
            let previousId = try XCTUnwrap(session.currentSessionId)

            let sharedState = SessionBackedSharedState(session: session)
            defer { withExtendedLifetime(sharedState) {} }
            let crashReports = makeCrashCacheReporter(sharedState: sharedState)
            session.setCrashSessionIdPublisher(crashReports.makeSessionIdPublisher())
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


        /// Saving the new session can invoke app code before the public did-reset notification.
        func testWorkerRotationCachesIdBeforeStorageReturns() throws {
            let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: #function)
            let writer = PausingSessionHistoryStorage()
            let session = DefaultSession(
                sessionsModel: SessionsModel(storage: storage, writer: writer),
                allowBackgroundSessionCreation: true,
                notificationCenter: NotificationCenter(),
                applicationActivity: { .active },
                scheduleDeadline: { _, _ in nil }
            )
            session.activate()
            let previousId = try XCTUnwrap(session.currentSessionId)
            let sharedState = SessionBackedSharedState(session: session)
            defer { withExtendedLifetime(sharedState) {} }
            let crashReports = makeCrashCacheReporter(sharedState: sharedState)
            session.setCrashSessionIdPublisher(crashReports.makeSessionIdPublisher())

            writer.pauseNextUpdate()
            let worker = DispatchWorkItem { session.rotateSession() }
            DispatchQueue.global().async(execute: worker)
            defer {
                writer.resumeUpdate()
                XCTAssertEqual(worker.wait(timeout: .now() + 5), .success)
            }

            XCTAssertTrue(writer.waitUntilUpdatePaused())
            let currentId = try XCTUnwrap(session.currentSessionId)
            XCTAssertNotEqual(currentId, previousId)
            XCTAssertEqual(cachedSessionId(in: crashReports), currentId)
        }


        // MARK: - Foreground-aware mode

        /// The first activation creates a session and publishes its crash metadata in that turn.
        func testFirstSessionCachesIdSameTurn() throws {
            let session = makeCrashCacheSession(allowBackgroundSessionCreation: false)
            let sharedState = SessionBackedSharedState(session: session)
            defer { withExtendedLifetime(sharedState) {} }
            let crashReports = makeCrashCacheReporter(sharedState: sharedState)
            session.setCrashSessionIdPublisher(crashReports.makeSessionIdPublisher())

            // Installed before the app became active: no session, and the cache holds no session ID.
            session.activate()
            XCTAssertNil(session.currentSessionId)
            XCTAssertNotNil(decodeCrashCustomData(from: crashReports.reporter.customData))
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
    }

#endif
