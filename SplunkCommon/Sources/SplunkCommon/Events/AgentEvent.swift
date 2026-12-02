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

/// AgentEvent describes a LogRecord Event, with mandatory and optional parameters.
public protocol AgentEvent {

    // MARK: - Event Identification

    /// Event domain, constant across all mobile events.
    var domain: String { get }

    /// Event name, specific for each event type.
    var name: String { get }

    /// Instrumentation scope attribute, defines a module from which the event was generated.
    var instrumentationScope: String { get }

    /// Component attribute, unique per event.
    var component: String { get }


    // MARK: - Event properties

    /// Session id, identifies a session during which the event occured.
    ///
    /// Current session's session id is added automatically to all signals if this property is `nil`.
    /// Also the automatically added session id does not overwrite this custom session id, if not `nil`.
    ///
    /// Set it to `noSessionId` for an event that has no session. The event then keeps no session and is
    /// dropped, instead of taking whatever session is current when it is converted to a span.
    var sessionId: String? { get set }

    /// Event timestamp. The time at which the event occured.
    var timestamp: Date? { get set }

    /// Event attributes.
    var attributes: [String: EventAttributeValue]? { get set }

    /// Event body, enclosed in `EventAttributeValue`.
    var body: EventAttributeValue? { get set }
}

extension AgentEvent {

    /// The session ID of an event that looked up its session and found none.
    ///
    /// It overwrites the session ID stamped when the event is converted to a span, and it is not a
    /// generated session ID, so the session policy drops that span.
    package static var noSessionId: String {
        ""
    }
}
