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

extension DefaultSession {

    // MARK: - Session limits

    /// Session inactivity timeout (defined in seconds).
    ///
    /// Default value is 15 minutes.
    var sessionTimeout: Double {
        let unitTest = testSessionTimeout
        let configuration = owner?.agentConfiguration.sessionTimeout
        let defaultValue = ConfigurationDefaults.sessionTimeout

        return unitTest ?? configuration ?? defaultValue
    }

    /// The maximal length of one session (defined in seconds).
    ///
    /// Default value is 1 hour.
    var maxSessionLength: Double {
        let unitTest = testMaxSessionLength
        let configuration = owner?.agentConfiguration.maxSessionLength
        let defaultValue = ConfigurationDefaults.maxSessionLength

        return unitTest ?? configuration ?? defaultValue
    }


    // MARK: - Length checks

    /// Callers must hold the access queue.
    func isSessionTooLong() -> Bool {
        let sessionLength = Date().timeIntervalSince(currentSession.start)
        return sessionLength > maxSessionLength
    }

    /// Callers must hold the access queue.
    func isInBackgroundTooLong() -> Bool {
        guard
            let enterBackground
        else {
            return false
        }

        let timeInBackground = Date().timeIntervalSince(enterBackground)
        return timeInBackground > sessionTimeout
    }
}
