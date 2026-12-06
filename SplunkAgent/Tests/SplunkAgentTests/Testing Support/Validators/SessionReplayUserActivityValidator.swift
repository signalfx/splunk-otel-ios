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
import XCTest

/// Reads the user activity that a Session Replay data event carries in its segment metadata.
final class SessionReplayUserActivityValidator {

    // MARK: - Reading

    /// Returns the Unix-millisecond timestamps in the event's `segmentMetadata` attribute.
    static func userActivity(of event: any AgentEvent) throws -> [Int] {
        let metadataValue = try XCTUnwrap(event.attributes?["segmentMetadata"])
        let metadataData = try XCTUnwrap(metadataValue.description.data(using: .utf8))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: metadataData) as? [String: Any])

        return try XCTUnwrap(json["userActivity"] as? [NSNumber]).map(\.intValue)
    }
}
