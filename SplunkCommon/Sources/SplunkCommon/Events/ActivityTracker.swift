//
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

/// A protocol for tracking activity within a session.
public protocol ActivityTracker {

    /// Records a telemetry activity event for the current session.
    ///
    /// - Parameter date: The timestamp of the activity.
    func trackActivity(at date: Date)
}


/// Tracks telemetry against the session that was selected when the signal started.
package protocol SessionAttributedActivityTracker: ActivityTracker {

    /// Records activity only if the selected session is still current when the update is applied.
    func trackActivity(at date: Date, sessionId: String)
}
