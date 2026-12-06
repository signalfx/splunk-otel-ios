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

import CiscoLogger
import Foundation
import OpenTelemetryApi
import OpenTelemetrySdk
import SplunkCommon
import Testing

@testable import SplunkAgent
@testable import SplunkCustomTracking
@testable import SplunkOpenTelemetry

/// A custom event whose own session lookup found no session is dropped.
///
/// That holds even if a session exists by the time the event is converted to a span. Log records that
/// never looked up a session, such as Interactions, still take the current session at conversion.
@Suite
struct SessionlessCustomEventTests {
    private static let sessionId = "0123456789abcdef0123456789abcdef"
    private static let laterSessionId = "fedcba9876543210fedcba9876543210"


    // MARK: - Event

    @Test
    func customEventNoSessionCarriesMarker() {
        let event = makeCustomEvent(sessionId: nil)

        #expect(event.sessionId == CustomTrackingDataEvent.noSessionId)
    }

    @Test
    func customEventKeepsTheSessionItFound() {
        let event = makeCustomEvent(sessionId: Self.sessionId)

        #expect(event.sessionId == Self.sessionId)
    }

    /// The event logs that it has no session, to a log pool that only this test reads.
    ///
    /// The event logs as it is created, and a new logger learns the settings of a new pool
    /// asynchronously, so the test gives the event a logger that has already reached the processor.
    @Test
    func customEventNoSessionIsLogged() async {
        let poolName = PackageIdentifier.instance(named: "sessionlessCustomEventTest-\(UUID().uuidString)")
        let destination = RecordingLogDestination()
        let processor = await DefaultLogProcessor(
            poolName: poolName,
            subsystem: PackageIdentifier.default,
            destinations: [destination]
        )
        .verbosity(.verbose)
        let logger = await DefaultLogAgent(poolName: poolName, category: "CustomTrackingDataEvent")
        let isReady = await destination.waitUntilReceiving(from: logger)
        #expect(isReady)

        _ = makeCustomEvent(sessionId: nil, logger: logger)

        #expect(await destination.waitForMessage(containing: "has no current session"))

        // Keeps the processor registered until the message has arrived
        withExtendedLifetime(processor) {}
    }


    // MARK: - Conversion

    @Test
    func convertedSessionlessEventDroppedIfLater() {
        let log = emitLogRecord(for: makeCustomEvent(sessionId: nil))

        let span = convert(log, currentSessionId: Self.laterSessionId)

        #expect(span?.attributes["session.id"] == .string(CustomTrackingDataEvent.noSessionId))
        #expect(exportedSpans(from: span).isEmpty)
    }

    @Test
    func convertedCustomEventKeepsItsOwnSession() {
        let log = emitLogRecord(for: makeCustomEvent(sessionId: Self.sessionId))

        let span = convert(log, currentSessionId: Self.laterSessionId)

        #expect(span?.attributes["session.id"] == .string(Self.sessionId))
        #expect(exportedSpans(from: span).count == 1)
    }

    /// Mirrors an Interactions log record, which carries no session ID of its own.
    @Test
    func convertedLogNoIdTakesCurrentSession() {
        let log = ReadableLogRecord(
            resource: Resource(),
            instrumentationScopeInfo: InstrumentationScopeInfo(name: "interactions-like"),
            timestamp: Date(),
            attributes: ["event.name": .string("action")]
        )

        let span = convert(log, currentSessionId: Self.sessionId)

        #expect(span?.attributes["session.id"] == .string(Self.sessionId))
        #expect(exportedSpans(from: span).count == 1)
    }


    // MARK: - Helpers

    private func makeCustomEvent(
        sessionId: String?,
        logger: DefaultLogAgent = DefaultLogAgent(poolName: PackageIdentifier.instance(), category: "CustomTrackingDataEvent")
    ) -> CustomTrackingDataEvent {
        CustomTrackingDataEvent(
            metadata: CustomTrackingMetadata(),
            data: CustomTrackingData(name: "purchase", component: "custom", attributes: [:]),
            sessionId: sessionId,
            logger: logger
        )
    }

    private func emitLogRecord(for event: any AgentEvent) -> ReadableLogRecord? {
        let recorder = LogRecordRecorder()
        let loggerProvider = LoggerProviderBuilder()
            .with(processors: [recorder])
            .build()

        loggerProvider.get(instrumentationScopeName: event.instrumentationScope)
            .logRecordBuilder()
            .build(with: event)
            .emit()

        return recorder.records.first
    }

    /// Converts the log record as the agent does, with `currentSessionId` stamped at span start.
    private func convert(_ log: ReadableLogRecord?, currentSessionId: String) -> SpanData? {
        guard let log else {
            return nil
        }

        let runtimeAttributes = CurrentSessionRuntimeAttributes(sessionId: currentSessionId)
        let spanRecorder = EndedSpanRecorder()
        let tracerProvider = TracerProviderBuilder()
            .add(
                spanProcessor: OTLPAttributesSpanProcessor(
                    with: runtimeAttributes,
                    activityTracker: IgnoringActivityTracker(),
                    ownsSessionId: true
                )
            )
            .add(spanProcessor: spanRecorder)
            .build()

        _ = OTLPLogToSpanExporter(agentVersion: "test", tracerProvider: tracerProvider)
            .export(logRecords: [log], explicitTimeout: nil)

        return spanRecorder.spans.first
    }

    private func exportedSpans(from span: SpanData?) -> [SpanData] {
        guard let span else {
            return []
        }

        let exporter = ExportedSpanRecorder()
        _ = SessionPolicySpanExporter(proxy: exporter).export(spans: [span], explicitTimeout: nil)

        return exporter.spans
    }
}

private final class ExportedSpanRecorder: SpanExporter {
    private(set) var spans: [SpanData] = []

    func export(spans: [SpanData], explicitTimeout _: TimeInterval?) -> SpanExporterResultCode {
        self.spans.append(contentsOf: spans)

        return .success
    }

    func flush(explicitTimeout _: TimeInterval?) -> SpanExporterResultCode {
        .success
    }

    func shutdown(explicitTimeout _: TimeInterval?) {}
}

private final class CurrentSessionRuntimeAttributes: RuntimeAttributes {
    private let sessionId: String

    init(sessionId: String) {
        self.sessionId = sessionId
    }

    var all: [String: Any] {
        ["session.id": sessionId]
    }
}

private struct IgnoringActivityTracker: ActivityTracker {
    func trackActivity(at _: Date) {}
}
