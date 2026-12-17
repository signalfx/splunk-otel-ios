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

    /// Limits in seconds, captured from one configuration value.
    var sessionLimits: (timeout: TimeInterval, maxLength: TimeInterval) {
        let configuration = owner?.agentConfiguration

        return (
            testSessionTimeout ?? configuration?.sessionTimeout ?? ConfigurationDefaults.sessionTimeout,
            testMaxSessionLength ?? configuration?.maxSessionLength ?? ConfigurationDefaults.maxSessionLength
        )
    }

    var sessionTimeout: TimeInterval {
        sessionLimits.timeout
    }

    var maxSessionLength: TimeInterval {
        sessionLimits.maxLength
    }


    // MARK: - Length checks

    /// Callers must hold the access queue.
    func isSessionTooLong(limit: TimeInterval) -> Bool {
        let sessionLength = Date().timeIntervalSince(currentSession.start)
        return sessionLength > limit
    }

    /// Callers must hold the access queue.
    func isInBackgroundTooLong(timeout: TimeInterval) -> Bool {
        guard
            let enterBackground
        else {
            return false
        }

        let timeInBackground = Date().timeIntervalSince(enterBackground)
        return timeInBackground > timeout
    }
}
