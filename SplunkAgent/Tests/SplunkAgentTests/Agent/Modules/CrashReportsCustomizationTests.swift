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
    import SplunkCommon
    import XCTest

    @testable import SplunkAgent
    @_spi(SplunkInternal) @testable import SplunkCrashReports

    /// Checks how the agent prepares and customizes the crash reports module.
    final class CrashReportsCustomizationTests: XCTestCase {

        // MARK: - Tests

        /// A session exists when the agent connects the crash reports module.
        ///
        /// Its ID must be in the crash data when `customizeModules()` returns, because a crash in the rest
        /// of the installation would otherwise be reported with no session and dropped at the next launch.
        func testCustomizeModulesCachesId() throws {
            let agent = try AgentTestBuilder.buildDefault()
            defer { withExtendedLifetime(agent) {} }
            let session = try XCTUnwrap(agent.currentSession as? DefaultSession)
            let sessionId = try XCTUnwrap(session.currentSessionId, "The agent builder activates a session")

            // The configuration turns the module off, so that installation does not enable a real crash
            // handler. Enabling is checked by `CrashReportsEnableTests`; here the flag stands in for it.
            let modulesManager = DefaultModulesManager(
                rawConfiguration: nil,
                moduleConfigurations: [CrashReportsConfiguration(isEnabled: false)],
                for: CrashReportsOnlyModulesPool.self
            ) { module in
                SplunkRum.prepareCrashReportsForInstallation(module, sharedState: agent.sharedState, session: session)
            }
            agent.modulesManager = modulesManager

            let crashReports = try XCTUnwrap(modulesManager.module(ofType: CrashReports.self))
            crashReports.isCrashReportingEnabled = true
            XCTAssertNil(cachedSessionId(in: crashReports), "The crash data held a session ID before customization")

            agent.customizeModules()

            XCTAssertEqual(
                cachedSessionId(in: crashReports),
                sessionId,
                "A crash right after customizeModules() would not record the session"
            )

            session.rotateSession()
            let rotatedId = try XCTUnwrap(session.currentSessionId)
            XCTAssertNotEqual(rotatedId, sessionId)
            XCTAssertEqual(cachedSessionId(in: crashReports), rotatedId)
        }


        func testInstallCachesIdBeforeEnable() throws {
            let agent = try AgentTestBuilder.buildDefault()
            let sessionId = try XCTUnwrap(agent.currentSession.currentSessionId)

            withExtendedLifetime(agent) {
                Self.verifyPreEnableCache(sharedState: agent.sharedState, session: agent.currentSession, expectedSessionId: sessionId)
            }
        }

        /// The fatal writer receives the session ID even if main cannot process a queued refresh.
        @MainActor
        func testOffMainInstallCachesId() {
            let sessionId = "0123456789abcdef0123456789abcdef"
            let sharedState = MockAgentSharedState(sessionId: sessionId)
            let installed = DispatchSemaphore(value: 0)

            DispatchQueue.global()
                .async {
                    defer { installed.signal() }

                    XCTAssertFalse(Thread.isMainThread)
                    Self.verifyPreEnableCache(sharedState: sharedState, session: nil, expectedSessionId: sessionId)
                }

            XCTAssertEqual(installed.wait(timeout: .now() + 5), .success, "Crash reporter installation waited for main.")
        }

        func testSessionlessInstallOmitsId() throws {
            let configuration = try ConfigurationTestBuilder.buildDefault()
            let agent = try AgentTestBuilder.build(with: configuration, session: NoOpSession())

            withExtendedLifetime(agent) {
                Self.verifyPreEnableCache(sharedState: agent.sharedState, session: agent.currentSession, expectedSessionId: nil)
            }
        }


        // MARK: - Helpers

        private static func verifyPreEnableCache(
            sharedState: any AgentSharedState,
            session: AgentSession?,
            expectedSessionId: String?
        ) {
            let previousHandler = NSGetUncaughtExceptionHandler()
            NSSetUncaughtExceptionHandler(nil)
            defer { NSSetUncaughtExceptionHandler(previousHandler) }

            var enableCount = 0
            let modulesManager = DefaultModulesManager(
                rawConfiguration: nil,
                moduleConfigurations: nil,
                for: CrashReportsOnlyModulesPool.self
            ) { module in
                SplunkRum.prepareCrashReportsForInstallation(module, sharedState: sharedState, session: session)
                guard let crashReports = module as? CrashReports else {
                    return
                }

                crashReports.debuggerCheck = { false }
                crashReports.enableCrashHandler = { [weak crashReports] in
                    enableCount += 1
                    let crashReports = try XCTUnwrap(crashReports)
                    XCTAssertFalse(crashReports.isCrashReportingEnabled)

                    XCTAssertEqual(cachedSessionId(in: crashReports), expectedSessionId, "The session ID must be cached before native enable.")
                }
            }

            XCTAssertEqual(enableCount, 1)
            XCTAssertEqual(modulesManager.module(ofType: CrashReports.self)?.isCrashReportingEnabled, true)
        }
    }


    // MARK: - Test Support

    /// A pool with the crash reports module only.
    private final class CrashReportsOnlyModulesPool: AgentModulesPool {
        static var `default`: [any Module.Type] {
            [CrashReports.self]
        }
    }

#endif
