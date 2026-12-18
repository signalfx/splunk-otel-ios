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

    @testable import SplunkAgent
    @_spi(SplunkInternal) @testable import SplunkCrashReports

    // MARK: - Fixtures

    func makeCrashCacheSession(
        allowBackgroundSessionCreation: Bool,
        notificationCenter: NotificationCenter = .default
    ) -> DefaultSession {
        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: UUID().uuidString)

        return DefaultSession(
            sessionsModel: SessionsModel(storage: storage),
            allowBackgroundSessionCreation: allowBackgroundSessionCreation,
            notificationCenter: notificationCenter,
            applicationActivity: { .inactive },
            scheduleDeadline: { _, _ in nil }
        )
    }

    /// The caller retains the shared state for as long as the reporter uses it.
    func makeCrashCacheReporter(sharedState: any AgentSharedState) -> CrashReports {
        let crashReports = CrashReports()
        crashReports.configureCrashReporter()
        crashReports.sharedState = sharedState

        // Stands in for `initializeCrashReporter()`, which would enable a real crash handler.
        crashReports.isCrashReportingEnabled = true

        return crashReports
    }


    // MARK: - Custom data

    func decodeCrashCustomData(from data: Data?) -> [String: String]? {
        guard let data else {
            return nil
        }

        return try? NSKeyedUnarchiver.unarchivedObject(
            ofClasses: [NSDictionary.self, NSString.self],
            from: data
        ) as? [String: String]
    }

    /// The session ID PLCrashReporter would write into a report now, or `nil`.
    func cachedSessionId(in crashReports: CrashReports) -> String? {
        cachedSessionId(from: crashReports.reporter.customData)
    }

    func cachedSessionId(from data: Data?) -> String? {
        decodeCrashCustomData(from: data)?[CrashReportCustomDataKeys.sessionId.rawValue]
    }


    // MARK: - Session-backed state

    /// Reads the session ID from a real `DefaultSession`, as `DefaultSharedState` does.
    ///
    /// The fixture holds an immutable reference, and `DefaultSession` synchronizes reads of its ID.
    /// A `Sendable` `DefaultSession` would let the compiler check this conformance.
    final class SessionBackedSharedState: AgentSharedState, @unchecked Sendable {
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
