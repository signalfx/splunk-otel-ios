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

import Foundation
import SplunkCommon

@_spi(SplunkInternal) @testable import SplunkCrashReports

// MARK: - Fixtures

/// The caller retains the shared state for as long as the reporter uses it.
func makeCrashCacheReporter(sharedState: any AgentSharedState, reportingEnabled: Bool = true) -> CrashReports {
    let crashReports = CrashReports()
    crashReports.configureCrashReporter()
    crashReports.sharedState = sharedState

    // Sets the flag without installing a real crash handler.
    crashReports.isCrashReportingEnabled = reportingEnabled

    return crashReports
}


// MARK: - Custom data

func decodeCrashCustomData(from data: Data) throws -> [String: String]? {
    try NSKeyedUnarchiver.unarchivedObject(
        ofClasses: [NSDictionary.self, NSString.self],
        from: data
    ) as? [String: String]
}

func readCrashCustomData(in crashReports: CrashReports) -> [String: String]? {
    guard let data = crashReports.reporter.customData else {
        return nil
    }

    return try? decodeCrashCustomData(from: data)
}
