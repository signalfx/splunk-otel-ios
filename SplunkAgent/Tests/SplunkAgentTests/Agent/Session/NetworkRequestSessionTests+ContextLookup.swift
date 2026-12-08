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
import OpenTelemetrySdk
import SplunkCommon
import XCTest

@testable import SplunkAgent
@testable import SplunkNetwork
@testable import SplunkOpenTelemetry

extension NetworkRequestSessionTests {

    func testReentrantParentLookupKeepsStartingSession() throws {
        let fixture = try makeFixture()
        bringToForeground(fixture)
        let firstId = try XCTUnwrap(fixture.session.currentSessionId)
        let method = "HEAD"
        let spanName = NetworkInstrumentationConstants.httpSpanNamePrefix + method
        let tracerProvider = try XCTUnwrap(fixture.traceProcessor.tracerProvider as? TracerProviderSdk)
        let drop = installSamplingAction(for: method, on: tracerProvider) { attributes in
            XCTAssertEqual(attributes[NetworkSpanAttributeKeys.sessionId], .string(firstId))
            return SpanSamplingActionSampler.Result(isSampled: false)
        }
        let manualTracer = tracerProvider.get(
            instrumentationName: NetworkInstrumentationConstants.instrumentationName,
            instrumentationVersion: SplunkRum.version
        )

        // The SDK reads the parent context before generating the outer span ID.
        let parent = ContextReadActionSpan { [session = fixture.session] in
            let manual = manualTracer.spanBuilder(spanName: spanName)
                .setAttribute(key: NetworkSpanAttributeKeys.sessionId, value: firstId)
                .startSpan()
            XCTAssertFalse(manual.isRecording)
            manual.end()
            session.rotateSession()
        }

        var request = URLRequest(url: HeldResponseURLProtocol.url(path: "/reentrant-parent-lookup"))
        request.httpMethod = method
        let httpSpan = OpenTelemetry.instance.contextProvider.withActiveSpan(parent) {
            startHttpSpan(request: request)
        }
        let span = try XCTUnwrap(httpSpan)
        XCTAssertTrue(drop.didRun)
        XCTAssertTrue(span.isRecording)
        XCTAssertNotEqual(try XCTUnwrap(fixture.session.currentSessionId), firstId)
        span.end()

        exportBufferedSpans(of: fixture)
        let endedIds = fixture.endedSpans.spans.filter { $0.name == spanName }.map(\.spanId)
        XCTAssertEqual(endedIds, [span.context.spanId])
        try assertExportedSession(firstId, for: span.context.spanId, in: fixture)
    }
}

/// Runs an action on the first context read without becoming a valid parent span.
private final class ContextReadActionSpan: Span {

    private let lock = NSLock()
    private var action: (() -> Void)?

    let description = "ContextReadActionSpan"
    let kind: SpanKind = .internal
    let isRecording = false
    var name = "context-read-action"
    var status: OpenTelemetryApi.Status = .unset

    var context: SpanContext {
        // Clear the action before invoking it because the nested span reads this context too.
        let pending = lock.withLock {
            defer { action = nil }
            return action
        }
        pending?()

        return SpanContext.create(traceId: .invalid, spanId: .invalid, traceFlags: TraceFlags(), traceState: TraceState())
    }

    init(action: @escaping () -> Void) {
        self.action = action
    }

    func setAttribute(key _: String, value _: AttributeValue?) {}

    func setAttributes(_: [String: AttributeValue]) {}

    func addEvent(name _: String) {}

    func addEvent(name _: String, timestamp _: Date) {}

    func addEvent(name _: String, attributes _: [String: AttributeValue]) {}

    func addEvent(name _: String, attributes _: [String: AttributeValue], timestamp _: Date) {}

    func recordException(_: any SpanException) {}

    func recordException(_: any SpanException, timestamp _: Date) {}

    func recordException(_: any SpanException, attributes _: [String: AttributeValue]) {}

    func recordException(_: any SpanException, attributes _: [String: AttributeValue], timestamp _: Date) {}

    func end() {}

    func end(time _: Date) {}
}
