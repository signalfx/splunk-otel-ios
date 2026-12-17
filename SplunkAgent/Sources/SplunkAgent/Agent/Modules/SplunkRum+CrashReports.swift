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
        static func prepareCrashReportsForInstallation(_ module: any Module, sharedState: any AgentSharedState) {
            (module as? SplunkCrashReports.CrashReports)?.sharedState = sharedState
        }

        /// Refreshes the session ID cached for a future crash report on every session transition.
        ///
        /// Returns the observer token. The agent keeps it and removes the observer when it is released.
        static func observeSessionTransitions(for crashReportsModule: SplunkCrashReports.CrashReports) -> NSObjectProtocol {
            let refreshSessionId = crashReportsModule.makeSessionIdRefreshHandler()
            return NotificationCenter.default.addObserver(
                forName: DefaultSession.sessionTransitionNotification,
                object: nil,
                queue: nil
            ) { notification in
                guard notification.object is SessionTransition else {
                    return
                }

                refreshSessionId()
            }
        }
    }

#endif
