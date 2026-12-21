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
import OpenTelemetryApi

/// The session selected by the network module before starting an HTTP span.
package struct NetworkSpanSessionSnapshot {

    private static let storageKey = "com.splunk.rum.networkSpanSessionSnapshot"

    /// A frame lives on the thread calling `startSpan()`.
    ///
    /// Parent lookup and sampling can both start other spans before the intended span reaches the processor.
    private final class Frame {
        let snapshot: NetworkSpanSessionSnapshot
        private var firstSpanId: SpanId?
        private var reentrantSpanIds: Set<SpanId> = []

        init(_ snapshot: NetworkSpanSessionSnapshot) {
            self.snapshot = snapshot
        }

        func record(_ spanId: SpanId) {
            if firstSpanId == nil {
                firstSpanId = spanId
            }
            else {
                reentrantSpanIds.insert(spanId)
            }
        }

        func contains(_ spanId: SpanId) -> Bool {
            firstSpanId == spanId || reentrantSpanIds.contains(spanId)
        }
    }

    package let sessionId: String?
    private let spanName: String
    private let startTime: Date

    package init(sessionId: String?, spanName: String, startTime: Date) {
        self.sessionId = sessionId
        self.spanName = spanName
        self.startTime = startTime
    }

    /// Makes the selection available to the agent during OpenTelemetry's synchronous span start.
    ///
    /// Even a nested start without a snapshot shadows the outer frame until it returns.
    package static func withValue<Result>(_ snapshot: Self?, _ start: () -> Result) -> Result {
        let storage = Thread.current.threadDictionary
        let previous = storage[storageKey]
        storage[storageKey] = snapshot.map(Frame.init)
        defer { storage[storageKey] = previous }

        return start()
    }

    /// OpenTelemetry generates the span ID before calling the sampler or start processors.
    package static func recordGeneratedSpanId(_ spanId: SpanId) {
        let frame = Thread.current.threadDictionary[storageKey] as? Frame
        frame?.record(spanId)
    }

    /// Consumes the selection for the agent's runtime processor.
    ///
    /// The caller checks the network scope. Only a span created within this frame with the
    /// request's name and start time can consume it.
    package static func consume(spanId: SpanId, spanName: String, startTime: Date) -> Self? {
        let storage = Thread.current.threadDictionary
        guard let frame = storage[storageKey] as? Frame,
            frame.contains(spanId),
            frame.snapshot.spanName == spanName,
            frame.snapshot.startTime == startTime
        else {
            return nil
        }

        storage.removeObject(forKey: storageKey)
        return frame.snapshot
    }
}
