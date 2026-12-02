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

@testable import SplunkAgent

/// An event manager that records every event it is asked to send.
final class RecordingEventManager: AgentEventManager {

    private struct DiscardingLogEventProcessor: LogEventProcessor {
        func sendEvent(_: any AgentEvent, completion: @escaping (Bool) -> Void) {
            completion(true)
        }

        func sendEvent(event _: any AgentEvent, immediateProcessing _: Bool, completion: @escaping (Bool) -> Void) {
            completion(true)
        }
    }

    private struct DiscardingTraceProcessor: TraceProcessor {}

    let logEventProcessor: LogEventProcessor = DiscardingLogEventProcessor()
    let traceProcessor: TraceProcessor = DiscardingTraceProcessor()

    private let lock = NSLock()
    private var storedEvents: [any AgentEvent] = []

    /// The events sent so far, in order.
    var events: [any AgentEvent] {
        lock.lock()
        defer { lock.unlock() }
        return storedEvents
    }

    /// The `session.start` events sent so far, in order.
    var sessionStartEvents: [SessionStartEvent] {
        events.compactMap { $0 as? SessionStartEvent }
    }

    init() {}

    convenience init(with _: any AgentConfigurationProtocol, agent _: SplunkRum) throws {
        self.init()
    }

    func publish(data _: any ModuleEventData, metadata _: any ModuleEventMetadata, completion: @escaping (Bool) -> Void) {
        completion(true)
    }

    func sendEvent(_ event: AgentEvent, persistImmediately _: Bool) {
        lock.lock()
        defer { lock.unlock() }
        storedEvents.append(event)
    }
}
