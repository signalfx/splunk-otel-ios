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

@testable import SplunkAgent
@testable import SplunkNetwork
@testable import SplunkOpenTelemetry

extension NetworkRequestSessionTests {

    func testRotationDuringSamplingKeepsStartingSession() throws {
        let fixture = try makeFixture()
        bringToForeground(fixture)
        let firstId = try XCTUnwrap(fixture.session.currentSessionId)
        let method = "HEAD"
        let tracerProvider = try XCTUnwrap(fixture.traceProcessor.tracerProvider as? TracerProviderSdk)
        let rotation = installSamplingAction(for: method, on: tracerProvider) { [session = fixture.session] attributes in
            XCTAssertEqual(attributes[NetworkSpanAttributeKeys.sessionId], .string(firstId))
            session.rotateSession()
            return nil
        }

        let request = startHeldRequest(path: "/rotated-during-sampling", method: method, in: fixture)
        let span = try XCTUnwrap(getCreationSpan(for: request.task))
        XCTAssertTrue(rotation.didRun)
        XCTAssertNotEqual(fixture.session.currentSessionId, firstId)

        guard finish([request], in: fixture) else {
            return
        }

        exportBufferedSpans(of: fixture)

        try assertExportedSession(firstId, for: span.context.spanId, in: fixture)
    }

    func testNestedAndManualSpansUseTheirOwnSession() throws {
        let fixture = try makeFixture()
        bringToForeground(fixture)
        let firstId = try XCTUnwrap(fixture.session.currentSessionId)
        let method = "HEAD"
        let spanName = NetworkInstrumentationConstants.httpSpanNamePrefix + method
        let tracerProvider = try XCTUnwrap(fixture.traceProcessor.tracerProvider as? TracerProviderSdk)
        var nestedSpanId: SpanId?
        var manualSpanId: SpanId?

        let rotation = installSamplingAction(for: method, on: tracerProvider) { [session = fixture.session] _ in
            session.rotateSession()

            var nestedRequest = URLRequest(url: HeldResponseURLProtocol.url(path: "/nested-during-sampling"))
            nestedRequest.httpMethod = method
            if let nestedSpan = startHttpSpan(request: nestedRequest) {
                nestedSpanId = nestedSpan.context.spanId
                nestedSpan.end()
            }

            let manualSpan = Self.startManualNetworkSpan(named: spanName, sessionId: firstId)
            manualSpanId = manualSpan.context.spanId
            manualSpan.end()
            return nil
        }

        let outer = startHeldRequest(path: "/outer-request", method: method, in: fixture)
        let outerSpan = try XCTUnwrap(getCreationSpan(for: outer.task))
        let secondId = try XCTUnwrap(fixture.session.currentSessionId)
        XCTAssertTrue(rotation.didRun)
        XCTAssertNotEqual(secondId, firstId)

        guard finish([outer], in: fixture) else {
            return
        }

        exportBufferedSpans(of: fixture)
        try assertExportedSession(firstId, for: outerSpan.context.spanId, in: fixture)
        try assertExportedSession(secondId, for: XCTUnwrap(nestedSpanId), in: fixture)
        try assertExportedSession(secondId, for: XCTUnwrap(manualSpanId), in: fixture)
    }

    func testCapturedSessionKeepsOnlySlot() throws {
        let fixture = try makeFixture()
        bringToForeground(fixture)
        let firstId = try XCTUnwrap(fixture.session.currentSessionId)
        let method = "HEAD"
        let tracerProvider = try XCTUnwrap(fixture.traceProcessor.tracerProvider as? TracerProviderSdk)
        let originalLimits = tracerProvider.getActiveSpanLimits()
        tracerProvider.updateActiveSpanLimits(SpanLimits().settingAttributeCountLimit(1))
        defer { tracerProvider.updateActiveSpanLimits(originalLimits) }

        let rotation = installSamplingAction(for: method, on: tracerProvider) { [session = fixture.session] attributes in
            XCTAssertEqual(attributes, [NetworkSpanAttributeKeys.sessionId: .string(firstId)])
            session.rotateSession()
            guard let secondId = session.currentSessionId else {
                XCTFail("The sampler did not create a replacement session")
                return nil
            }

            return SpanSamplingActionSampler.Result(
                isSampled: true,
                attributes: [NetworkSpanAttributeKeys.sessionId: .string(secondId)]
            )
        }

        let request = startHeldRequest(path: "/one-attribute-slot", method: method, in: fixture)
        let span = try XCTUnwrap(getCreationSpan(for: request.task))
        XCTAssertTrue(rotation.didRun)
        XCTAssertNotEqual(fixture.session.currentSessionId, firstId)

        guard finish([request], in: fixture) else {
            return
        }

        exportBufferedSpans(of: fixture)
        let exported = fixture.exporter.spans.filter { $0.spanId == span.context.spanId }
        XCTAssertEqual(exported.count, 1)
        XCTAssertEqual(exported.first?.attributes, [NetworkSpanAttributeKeys.sessionId: .string(firstId)])
    }

    func testSamplingDropDoesNotCarrySessionToLaterSpans() throws {
        let fixture = try makeFixture()
        bringToForeground(fixture)
        let firstId = try XCTUnwrap(fixture.session.currentSessionId)
        let method = "HEAD"
        let tracerProvider = try XCTUnwrap(fixture.traceProcessor.tracerProvider as? TracerProviderSdk)
        let drop = installSamplingAction(for: method, on: tracerProvider) { [session = fixture.session] attributes in
            XCTAssertEqual(attributes[NetworkSpanAttributeKeys.sessionId], .string(firstId))
            session.rotateSession()
            return SpanSamplingActionSampler.Result(isSampled: false)
        }

        let droppedURL = HeldResponseURLProtocol.url(path: "/dropped-during-sampling")
        var droppedRequest = URLRequest(url: droppedURL)
        droppedRequest.httpMethod = method
        let droppedSpan = try XCTUnwrap(startHttpSpan(request: droppedRequest))
        XCTAssertFalse(droppedSpan.isRecording)
        droppedSpan.end()
        XCTAssertTrue(drop.didRun)
        let secondId = try XCTUnwrap(fixture.session.currentSessionId)
        XCTAssertNotEqual(secondId, firstId)

        let spanName = NetworkInstrumentationConstants.httpSpanNamePrefix + method
        let manualSpan = Self.startManualNetworkSpan(named: spanName, sessionId: firstId)
        manualSpan.end()
        let next = startHeldRequest(path: "/after-sampling-drop", method: method, in: fixture)
        let nextSpan = try XCTUnwrap(getCreationSpan(for: next.task))

        guard finish([next], in: fixture) else {
            return
        }

        exportBufferedSpans(of: fixture)
        XCTAssertTrue(exportedSpans(for: droppedURL, in: fixture).isEmpty)
        try assertExportedSession(secondId, for: manualSpan.context.spanId, in: fixture)
        try assertExportedSession(secondId, for: nextSpan.context.spanId, in: fixture)
    }

    // MARK: - Sampling helpers

    func installSamplingAction(
        for method: String,
        on tracerProvider: TracerProviderSdk,
        action: @escaping ([String: AttributeValue]) -> (any Decision)?
    ) -> SpanSamplingActionSampler {
        let original = tracerProvider.getActiveSampler()
        let sampler = SpanSamplingActionSampler(
            delegate: original,
            spanName: NetworkInstrumentationConstants.httpSpanNamePrefix + method,
            action: action
        )
        tracerProvider.updateActiveSampler(sampler)
        addTeardownBlock { tracerProvider.updateActiveSampler(original) }

        return sampler
    }

    func assertExportedSession(
        _ sessionId: String,
        for spanId: SpanId,
        in fixture: NetworkSessionFixture,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let exported = fixture.exporter.spans.filter { $0.spanId == spanId }
        XCTAssertEqual(exported.count, 1, file: file, line: line)
        let span = try XCTUnwrap(exported.first, file: file, line: line)
        XCTAssertEqual(span.attributes[NetworkSpanAttributeKeys.sessionId], .string(sessionId), file: file, line: line)
    }

    private static func startManualNetworkSpan(named name: String, sessionId: String) -> any Span {
        let tracer = OpenTelemetry.instance.tracerProvider.get(
            instrumentationName: NetworkInstrumentationConstants.instrumentationName,
            instrumentationVersion: SplunkRum.version
        )

        return tracer.spanBuilder(spanName: name)
            .setAttribute(key: NetworkSpanAttributeKeys.sessionId, value: sessionId)
            .startSpan()
    }
}
