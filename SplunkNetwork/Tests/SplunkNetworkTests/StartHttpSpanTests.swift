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

import OpenTelemetryApi
import OpenTelemetrySdk
import SplunkCommon
import XCTest

@testable import SplunkNetwork

final class StartHttpSpanTests: XCTestCase {

    func testStartHttpSpanWithInternalSDKMarkedRequestReturnsNil() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com/v1/rum"))
        let request = InternalNetworkRequestMarker.mark(URLRequest(url: url))

        let span = startHttpSpan(request: request)

        XCTAssertNil(span)
    }

    func testStartHttpSpanWithExistingTraceparentReturnsSpan() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com/customer-request"))
        var request = URLRequest(url: url)
        request.setValue("00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01", forHTTPHeaderField: "traceparent")

        let span = startHttpSpan(request: request)

        XCTAssertNotNil(span)
        span?.end()
    }

    func testStandaloneSpanKeepsSessionSeenBySampler() throws {
        let state = StandaloneSharedState(sessionId: "session-a")

        let span = try exportStandaloneSpan(sharedState: state) { attributes in
            XCTAssertEqual(attributes[NetworkSpanAttributeKeys.sessionId], .string("session-a"))
            state.updateSessionId("session-b")
        }

        XCTAssertEqual(state.sessionId, "session-b")
        XCTAssertEqual(span.attributes[NetworkSpanAttributeKeys.sessionId], .string("session-a"))
    }

    func testStandaloneSpanExportsWithoutSession() throws {
        let state = StandaloneSharedState(sessionId: "")

        let span = try exportStandaloneSpan(sharedState: state) { attributes in
            XCTAssertNil(attributes[NetworkSpanAttributeKeys.sessionId])
        }

        XCTAssertNil(span.attributes[NetworkSpanAttributeKeys.sessionId])
    }

    private func exportStandaloneSpan(
        sharedState: StandaloneSharedState,
        onSample: @escaping ([String: AttributeValue]) -> Void
    ) throws -> SpanData {
        let method = "STANDALONE"
        let spanName = NetworkInstrumentationConstants.httpSpanNamePrefix + method
        let exporter = StandaloneSpanExporter()
        let provider = TracerProviderBuilder()
            .with(sampler: StandaloneSpanSampler(spanName: spanName, onSample: onSample))
            .add(spanProcessor: SimpleSpanProcessor(spanExporter: exporter))
            .build()

        let manager = NetworkInstrumentationManager.shared
        let originalModule = manager.getModule()
        let originalProvider = OpenTelemetry.instance.tracerProvider
        var module: NetworkInstrumentation? = NetworkInstrumentation()
        module?.sharedState = sharedState
        manager.setModule(module)
        OpenTelemetry.registerTracerProvider(tracerProvider: provider)
        defer {
            OpenTelemetry.registerTracerProvider(tracerProvider: originalProvider)
            // Release the module before restoring the singleton pointer. Its deinit queues a clear.
            module = nil
            manager.setModule(originalModule)
        }

        let url = try XCTUnwrap(URL(string: "https://example.com/standalone-request"))
        var request = URLRequest(url: url)
        request.httpMethod = method
        let span = try XCTUnwrap(startHttpSpan(request: request))
        span.end()
        provider.forceFlush()

        let exported = exporter.spans.filter { $0.spanId == span.context.spanId }
        XCTAssertEqual(exported.count, 1)
        return try XCTUnwrap(exported.first)
    }
}

/// The lock protects the mutable session ID when this state is read during instrumentation.
private final class StandaloneSharedState: AgentSharedState, @unchecked Sendable {
    let agentVersion = "test"
    private let lock = NSLock()
    private var storedSessionId: String

    var sessionId: String {
        lock.withLock { storedSessionId }
    }

    init(sessionId: String) {
        storedSessionId = sessionId
    }

    func applicationState(for _: Date) -> String? {
        nil
    }

    func updateSessionId(_ sessionId: String) {
        lock.withLock { storedSessionId = sessionId }
    }
}

private final class StandaloneSpanSampler: Sampler {
    let description = "StandaloneSpanSampler"
    private let spanName: String
    private let onSample: ([String: AttributeValue]) -> Void

    init(spanName: String, onSample: @escaping ([String: AttributeValue]) -> Void) {
        self.spanName = spanName
        self.onSample = onSample
    }

    // swiftlint:disable:next function_parameter_count
    func shouldSample(
        parentContext: SpanContext?,
        traceId: TraceId,
        name: String,
        kind: SpanKind,
        attributes: [String: AttributeValue],
        parentLinks: [SpanData.Link]
    ) -> Decision {
        if name == spanName {
            onSample(attributes)
        }

        return Samplers.alwaysOn.shouldSample(
            parentContext: parentContext,
            traceId: traceId,
            name: name,
            kind: kind,
            attributes: attributes,
            parentLinks: parentLinks
        )
    }
}

private final class StandaloneSpanExporter: SpanExporter {
    private let lock = NSLock()
    private var recordedSpans: [SpanData] = []

    var spans: [SpanData] {
        lock.withLock { recordedSpans }
    }

    func export(spans: [SpanData], explicitTimeout _: TimeInterval?) -> SpanExporterResultCode {
        lock.withLock { recordedSpans.append(contentsOf: spans) }
        return .success
    }

    func flush(explicitTimeout _: TimeInterval?) -> SpanExporterResultCode {
        .success
    }

    func shutdown(explicitTimeout _: TimeInterval?) {}
}
