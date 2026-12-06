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

internal import CiscoLogger
import Foundation
internal import SplunkCommon
internal import SplunkCustomTracking

// MARK: - Custom Tracking data event

struct CustomTrackingDataEvent: AgentEvent {

    // MARK: - Properties

    let domain: String
    let name: String
    let instrumentationScope: String
    let component: String
    var sessionId: String?
    var timestamp: Date?
    var attributes: [String: SplunkCommon.EventAttributeValue]?
    var body: SplunkCommon.EventAttributeValue?

    private let internalLogger: DefaultLogAgent


    // MARK: - Initialization

    /// Creates the event in the session that is current when it is published.
    ///
    /// With no current session, `sessionId` is set to `noSessionId`, so the
    /// event is dropped rather than taking a session created before it is converted to a span.
    ///
    /// `logger` is the logger of the event: a test gives one that writes to a log pool of its own, so that it
    /// reads only its own messages.
    init(
        metadata: CustomTrackingMetadata,
        data: CustomTrackingData,
        sessionId: String?,
        logger: DefaultLogAgent = DefaultLogAgent(poolName: PackageIdentifier.instance(), category: "CustomTrackingDataEvent")
    ) {
        internalLogger = logger
        domain = "data"
        name = data.name
        instrumentationScope = "com.splunk.rum.customtracking"
        component = data.component
        self.sessionId = sessionId ?? Self.noSessionId
        timestamp = metadata.timestamp
        attributes = data.attributes

        body = nil
        if sessionId == nil {
            internalLogger.log(level: .debug) {
                "The custom event has no current session, so it is dropped."
            }
        }
    }
}
