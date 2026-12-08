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
import OpenTelemetryApi
import OpenTelemetrySdk
import SplunkCommon

public class OTLPLogToSpanExporter: LogRecordExporter {

    // MARK: - Span creation context

    /// The explicit session field carried by the log, including an empty string for absence.
    @TaskLocal
    static var selectedSessionId: String?


    // MARK: - Private properties

    private let agentVersion: String

    private let tracerProvider: () -> any TracerProvider

    private let spanFlusher: (TimeInterval?) -> ExportResult

    /// Internal Logger.
    private let logger = DefaultLogAgent(poolName: PackageIdentifier.instance(), category: "Log to Span Exporter")


    // MARK: - Initialization

    convenience init(agentVersion: String) {
        self.init(
            agentVersion: agentVersion,
            tracerProviderProvider: { OpenTelemetry.instance.tracerProvider },
            spanFlusher: { timeout in
                Self.flushTracerProvider(OpenTelemetry.instance.tracerProvider, timeout: timeout)
            }
        )
    }

    convenience init(agentVersion: String, tracerProvider: any TracerProvider) {
        self.init(
            agentVersion: agentVersion,
            tracerProviderProvider: { tracerProvider },
            spanFlusher: { timeout in
                Self.flushTracerProvider(tracerProvider, timeout: timeout)
            }
        )
    }

    init(
        agentVersion: String,
        tracerProviderProvider: @escaping () -> any TracerProvider,
        spanFlusher: @escaping (TimeInterval?) -> ExportResult
    ) {
        self.agentVersion = agentVersion
        tracerProvider = tracerProviderProvider
        self.spanFlusher = spanFlusher
    }


    // MARK: - LogRecordExporter protocol implementation

    public func export(logRecords: [OpenTelemetrySdk.ReadableLogRecord], explicitTimeout _: TimeInterval?) -> OpenTelemetrySdk.ExportResult {

        let tracer = tracerProvider()
            .get(
                instrumentationName: "LogToSpan",
                instrumentationVersion: agentVersion
            )

        for log in logRecords {

            guard
                let spanName = spanName(from: log),
                !spanName.isEmpty
            else {
                logger.log(level: .error) {
                    "Missing span name for log record"
                }
                continue
            }

            let builder = tracer.spanBuilder(spanName: spanName).setStartTime(time: log.timestamp)
            let sessionKey = SessionAttributeKeys.sessionId
            let sessionId: String?
            if case let .string(value)? = log.attributes[sessionKey] {
                sessionId = value
                // Reserve the field before runtime attributes or the log payload fill the span.
                _ = builder.setAttribute(key: sessionKey, value: .string(value))
            }
            else {
                sessionId = nil
            }

            let span = Self.$selectedSessionId.withValue(sessionId) {
                builder.startSpan()
            }
            if let sessionId {
                span.setAttribute(key: sessionKey, value: .string(sessionId))
            }

            for (key, value) in log.attributes where key != sessionKey || sessionId == nil {
                span.setAttribute(key: key, value: value)
            }

            span.setAttribute(key: "body", value: log.body)

            span.end(time: log.timestamp)
        }
        return .success
    }

    private func spanName(from log: ReadableLogRecord) -> String? {
        // Check for `eventName` property first
        // ‼️ uncomment once the `eventName` log record attribute is implemented
        // https://github.com/open-telemetry/opentelemetry-specification/blob/v1.45.0/specification/logs/data-model.md#field-eventname
        //
        // if let eventName = log.eventName {
        //     return eventName
        // } else

        // Then check for `event.name` attribute
        // Note: Using string literal as event.name is not yet in SemanticConventions
        if let eventName = log.attributes["event.name"]?.description {
            return eventName
        }

        // Add a defalt span name for all other logs
        return "splunk.log"
    }

    public func shutdown(explicitTimeout _: TimeInterval?) {}

    public func forceFlush(explicitTimeout: TimeInterval?) -> OpenTelemetrySdk.ExportResult {
        spanFlusher(explicitTimeout)
    }

    /// Flushes an SDK tracer provider and reports whether the request was accepted.
    static func flushTracerProvider(
        _ tracerProvider: any TracerProvider,
        timeout: TimeInterval?
    ) -> ExportResult {
        guard let tracerProvider = tracerProvider as? TracerProviderSdk else {
            return .failure
        }

        tracerProvider.forceFlush(timeout: timeout)
        return .success
    }
}
