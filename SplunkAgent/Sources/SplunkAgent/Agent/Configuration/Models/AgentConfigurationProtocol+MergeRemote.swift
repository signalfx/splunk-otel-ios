//
/*
Copyright 2025 Splunk Inc.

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

extension AgentConfigurationProtocol {

    /// Applies the session limits from a remote configuration.
    ///
    /// A limit of zero or less is ignored and the current value stays, because it would end or
    /// rotate the session at once.
    mutating func mergeRemote(_ remote: RemoteConfiguration?) {
        guard let remote else {
            return
        }

        let mrum = remote.configuration.mrum

        if mrum.sessionTimeout > 0 {
            sessionTimeout = mrum.sessionTimeout
        }

        if mrum.maxSessionLength > 0 {
            maxSessionLength = mrum.maxSessionLength
        }
    }
}
