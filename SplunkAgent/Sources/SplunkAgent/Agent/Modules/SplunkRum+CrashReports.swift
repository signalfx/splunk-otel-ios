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
    internal import SplunkCommon
    @_spi(SplunkInternal) internal import SplunkCrashReports

    extension SplunkRum {

        /// Gives crash reporting its session provider before the native handler is enabled.
        static func prepareCrashReportsForInstallation(
            _ module: any Module,
            sharedState: any AgentSharedState,
            session: AgentSession?
        ) {
            guard let crashReports = module as? SplunkCrashReports.CrashReports else {
                return
            }

            crashReports.sharedState = sharedState
            (session as? DefaultSession)?.setCrashSessionIdPublisher(crashReports.makeSessionIdPublisher())
        }
    }

#endif
