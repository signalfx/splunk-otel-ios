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

    final class CrashReportsSessionTransitionTests: XCTestCase {

        // MARK: - Tests

        func testDeviceRefreshKeepsCommittedId() {
            let sharedState = MockAgentSharedState(sessionId: "provider")
            defer { withExtendedLifetime(sharedState) {} }
            let crashReports = makeCrashCacheReporter(sharedState: sharedState)
            let publish = crashReports.makeSessionIdPublisher()

            publish("committed")
            crashReports.refreshCachedSessionId()
            XCTAssertEqual(cachedSessionId(in: crashReports), "committed")

            publish(nil)
            crashReports.refreshCachedSessionId()
            XCTAssertNotNil(decodeCrashCustomData(from: crashReports.reporter.customData))
            XCTAssertNil(cachedSessionId(in: crashReports))
        }

        /// A crash in the background grace period keeps its session: the cached ID is removed only
        /// when the session ends at the timeout.
        func testCacheKeepsIdUntilExpiry() throws {
            let clock = DefaultSessionTests.TestClock(now: Date())
            let activity = DefaultSessionTests.TestActivity(.inactive)
            let lifecycle = NotificationCenter()
            let scheduler = ManualDeadlineScheduler()
            let session = DefaultSession(
                sessionsModel: SessionsModel(storage: UserDefaultsStorageTestBuilder.buildCleanStorage(named: UUID().uuidString)),
                clock: { clock.now },
                idGenerator: { [ids = TestIdGenerator()] in ids.make() },
                notificationCenter: lifecycle,
                applicationActivity: { activity.value },
                scheduleDeadline: { deadline, call in
                    scheduler.schedule(at: deadline, run: call)
                }
            )
            session.testSessionTimeout = 900
            session.testMaxSessionLength = 14_400
            let agent = try AgentTestBuilder.build(with: ConfigurationTestBuilder.buildDefault(), session: session)
            defer { withExtendedLifetime(agent) {} }

            let crashReports = makeCrashCacheReporter(sharedState: agent.sharedState)
            session.setCrashSessionIdPublisher(crashReports.makeSessionIdPublisher())

            // The first activation creates the session, which the crash reporter caches.
            activity.value = .active
            lifecycle.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            let firstId = try XCTUnwrap(session.currentSessionId)
            XCTAssertEqual(firstId, "session-1")
            XCTAssertEqual(cachedSessionId(in: crashReports), firstId)

            // 600 s into the background the session is still current, so a refresh keeps its ID.
            lifecycle.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            clock.advance(by: 600)
            scheduler.runDue(at: clock.now)
            crashReports.refreshCachedSessionId()
            assertCachedSessionIdStays(firstId, in: crashReports)
            XCTAssertEqual(session.currentSessionId, firstId)

            // At 901 s the deadline ends the session and the cache is cleared.
            clock.advance(by: 301)
            scheduler.runDue(at: clock.now)
            XCTAssertNil(session.currentSessionId)
            XCTAssertNil(cachedSessionId(in: crashReports))
        }


        // MARK: - Helpers

        /// Checks that the cached session ID stays `sessionId` for one second, while updates already
        /// queued on the crash reporter's queue and on the main queue run.
        private func assertCachedSessionIdStays(
            _ sessionId: String,
            in crashReports: CrashReports,
            file: StaticString = #filePath,
            line: UInt = #line
        ) {
            let reporter = crashReports.reporter
            let changed = expectation(
                for: NSPredicate { _, _ in
                    cachedSessionId(from: reporter.customData) != sessionId
                },
                evaluatedWith: crashReports
            )
            changed.isInverted = true
            wait(for: [changed], timeout: 1)
            XCTAssertEqual(cachedSessionId(in: crashReports), sessionId, file: file, line: line)
        }
    }

#endif
