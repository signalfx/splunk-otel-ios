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

        private static let sessionIdKey = CrashReportCustomDataKeys.sessionId.rawValue


        // MARK: - Tests

        /// A session exists when the agent connects the crash reports module.
        ///
        /// Its ID must be in the crash data when `customizeModules()` returns, because a crash in the rest
        /// of the installation would otherwise be reported with no session and dropped at the next launch.
        func testCustomizeModulesStoresIdInCrashData() throws {
            let agent = try AgentTestBuilder.buildDefault()
            let sessionId = try XCTUnwrap(agent.currentSession.currentSessionId, "The agent builder activates a session")

            // The configuration turns the module off, so that installation does not enable a real crash
            // handler. Enabling is checked by `CrashReportsEnableTests`; here the flag stands in for it.
            let modulesManager = DefaultModulesManager(
                rawConfiguration: nil,
                moduleConfigurations: [CrashReportsConfiguration(isEnabled: false)],
                for: CrashReportsOnlyModulesPool.self
            ) { module in
                SplunkRum.prepareCrashReportsForInstallation(module, sharedState: agent.sharedState)
            }
            agent.modulesManager = modulesManager

            let crashReports = try XCTUnwrap(modulesManager.module(ofType: CrashReports.self))
            crashReports.isCrashReportingEnabled = true
            XCTAssertNil(sessionIdInCrashData(of: crashReports), "The crash data held a session ID before customization")

            agent.customizeModules()

            XCTAssertEqual(
                sessionIdInCrashData(of: crashReports),
                sessionId,
                "A crash right after customizeModules() would not record the session"
            )
        }


        func testInstallSeedsSessionIdBeforeEnable() throws {
            let agent = try AgentTestBuilder.buildDefault()
            let sessionId = try XCTUnwrap(agent.currentSession.currentSessionId)

            withExtendedLifetime(agent) {
                Self.verifyPreEnableCache(sharedState: agent.sharedState, expectedSessionId: sessionId)
            }
        }

        /// The fatal writer receives the session ID even if main cannot process a queued refresh.
        @MainActor
        func testOffMainInstallSeedsSessionIdBeforeEnable() {
            let sessionId = "0123456789abcdef0123456789abcdef"
            let sharedState = MockAgentSharedState(sessionId: sessionId)
            let installed = DispatchSemaphore(value: 0)

            DispatchQueue.global()
                .async {
                    defer { installed.signal() }

                    XCTAssertFalse(Thread.isMainThread)
                    Self.verifyPreEnableCache(sharedState: sharedState, expectedSessionId: sessionId)
                }

            XCTAssertEqual(installed.wait(timeout: .now() + 5), .success, "Crash reporter installation waited for main.")
        }

        func testInstallWithoutSessionLeavesIdAbsent() throws {
            let configuration = try ConfigurationTestBuilder.buildDefault()
            let agent = try AgentTestBuilder.build(with: configuration, session: NoOpSession())

            withExtendedLifetime(agent) {
                Self.verifyPreEnableCache(sharedState: agent.sharedState, expectedSessionId: nil)
            }
        }


        // MARK: - Helpers

        private static func verifyPreEnableCache(sharedState: any AgentSharedState, expectedSessionId: String?) {
            let previousHandler = NSGetUncaughtExceptionHandler()
            NSSetUncaughtExceptionHandler(nil)
            defer { NSSetUncaughtExceptionHandler(previousHandler) }

            var enableCount = 0
            let modulesManager = DefaultModulesManager(
                rawConfiguration: nil,
                moduleConfigurations: nil,
                for: CrashReportsOnlyModulesPool.self
            ) { module in
                SplunkRum.prepareCrashReportsForInstallation(module, sharedState: sharedState)
                guard let crashReports = module as? CrashReports else {
                    return
                }

                crashReports.debuggerCheck = { false }
                crashReports.enableCrashHandler = { [weak crashReports] in
                    enableCount += 1
                    let crashReports = try XCTUnwrap(crashReports)
                    XCTAssertFalse(crashReports.isCrashReportingEnabled)

                    let snapshot = crashData(of: crashReports)
                    XCTAssertEqual(snapshot?[sessionIdKey], expectedSessionId, "The session ID must be cached before native enable.")
                }
            }

            XCTAssertEqual(enableCount, 1)
            XCTAssertEqual(modulesManager.module(ofType: CrashReports.self)?.isCrashReportingEnabled, true)
        }

        /// The session ID PLCrashReporter would write into a report now, or `nil`.
        private func sessionIdInCrashData(of crashReports: CrashReports) -> String? {
            Self.crashData(of: crashReports)?[Self.sessionIdKey]
        }

        private static func crashData(of crashReports: CrashReports) -> [String: String]? {
            guard let data = crashReports.reporter.customData else {
                return nil
            }

            return try? NSKeyedUnarchiver.unarchivedObject(
                ofClasses: [NSDictionary.self, NSString.self],
                from: data
            ) as? [String: String]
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
