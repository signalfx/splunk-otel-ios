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

/// Records spans through the OpenTelemetry API only, and stamps a session ID at span start as the
/// agent's attribute processor does.
final class RecordingTracerProvider: TracerProvider {
    let tracer: RecordingTracer

    init(stampedSessionId: String) {
        tracer = RecordingTracer(stampedSessionId: stampedSessionId)
    }

    func get(
        instrumentationName _: String,
        instrumentationVersion _: String?,
        schemaUrl _: String?,
        attributes _: [String: AttributeValue]?
    ) -> any Tracer {
        tracer
    }
}

final class RecordingTracer: Tracer {
    let stampedSessionId: String
    private(set) var spans: [RecordingSpan] = []

    init(stampedSessionId: String) {
        self.stampedSessionId = stampedSessionId
    }

    func spanBuilder(spanName: String) -> SpanBuilder {
        RecordingSpanBuilder(spanName: spanName) { [weak self] span in
            guard let self else {
                return
            }

            span.setAttribute(key: "session.id", value: .string(stampedSessionId))
            spans.append(span)
        }
    }
}

final class RecordingSpanBuilder: SpanBuilder {
    private let spanName: String
    private let onStart: (RecordingSpan) -> Void

    init(spanName: String, onStart: @escaping (RecordingSpan) -> Void) {
        self.spanName = spanName
        self.onStart = onStart
    }

    func setParent(_: Span) -> Self {
        self
    }

    func setParent(_: SpanContext) -> Self {
        self
    }

    func setNoParent() -> Self {
        self
    }

    func addLink(spanContext _: SpanContext) -> Self {
        self
    }

    func addLink(spanContext _: SpanContext, attributes _: [String: AttributeValue]) -> Self {
        self
    }

    func setAttribute(key _: String, value _: AttributeValue) -> Self {
        self
    }

    func setSpanKind(spanKind _: SpanKind) -> Self {
        self
    }

    func setStartTime(time _: Date) -> Self {
        self
    }

    func setActive(_: Bool) -> Self {
        self
    }

    func startSpan() -> Span {
        let span = RecordingSpan(name: spanName)
        onStart(span)

        return span
    }

    // swift-format-ignore: AmbiguousTrailingClosureOverload
    func withActiveSpan<T>(_ operation: (any SpanBase) throws -> T) rethrows -> T {
        try operation(startSpan())
    }

    #if canImport(_Concurrency)
        // swift-format-ignore: AmbiguousTrailingClosureOverload
        func withActiveSpan<T>(_ operation: (any SpanBase) async throws -> T) async rethrows -> T {
            try await operation(startSpan())
        }
    #endif
}

final class RecordingSpan: Span {
    let kind = SpanKind.internal
    let context = SpanContext.create(
        traceId: TraceId.random(),
        spanId: SpanId.random(),
        traceFlags: TraceFlags(),
        traceState: TraceState()
    )
    let isRecording = true
    var status = Status.unset
    var name: String
    private(set) var attributes: [String: AttributeValue] = [:]

    var description: String {
        "RecordingSpan(\(name))"
    }

    init(name: String) {
        self.name = name
    }

    func setAttribute(key: String, value: AttributeValue?) {
        attributes[key] = value
    }

    func setAttributes(_ attributes: [String: AttributeValue]) {
        self.attributes.merge(attributes) { _, new in new }
    }

    func addEvent(name _: String) {}
    func addEvent(name _: String, timestamp _: Date) {}
    func addEvent(name _: String, attributes _: [String: AttributeValue]) {}
    func addEvent(name _: String, attributes _: [String: AttributeValue], timestamp _: Date) {}
    func recordException(_: SpanException) {}
    func recordException(_: SpanException, timestamp _: Date) {}
    func recordException(_: SpanException, attributes _: [String: AttributeValue]) {}
    func recordException(_: SpanException, attributes _: [String: AttributeValue], timestamp _: Date) {}
    func end() {}
    func end(time _: Date) {}
}
