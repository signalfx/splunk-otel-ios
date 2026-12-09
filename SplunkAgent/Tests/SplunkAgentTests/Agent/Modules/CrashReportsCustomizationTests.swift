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

    /// Checks what `customizeModules()` does for the crash reports module.
    final class CrashReportsCustomizationTests: XCTestCase {

        private let sessionIdKey = CrashReportCustomDataKeys.sessionId.rawValue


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
            )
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


        // MARK: - Helpers

        /// The session ID PLCrashReporter would write into a report now, or `nil`.
        private func sessionIdInCrashData(of crashReports: CrashReports) -> String? {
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

    /// A pool with the crash reports module only.
    private final class CrashReportsOnlyModulesPool: AgentModulesPool {
        static var `default`: [any Module.Type] {
            [CrashReports.self]
        }
    }

#endif
