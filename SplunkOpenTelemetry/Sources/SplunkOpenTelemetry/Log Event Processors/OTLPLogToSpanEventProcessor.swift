//
/*
Copyright 2024 Splunk Inc.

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
import SplunkOpenTelemetryBackgroundExporter

/// OTLPLogEventProcessor converts OpenTelemetry Logs to Spans and emits them through a standard infrastructure for Span.
public class OTLPLogToSpanEventProcessor: LogEventProcessor {

    // MARK: - Inline types

    private struct InitializationState {
        let loggerProvider: LoggerProvider

        #if DEBUG
            let resource: Resource
        #endif
    }

    // MARK: - Private properties

    /// OTel logger provider.
    private let loggerProvider: LoggerProvider

    /// Logger background dispatch queue.
    private let backgroundQueue = DispatchQueue(
        label: PackageIdentifier.default(named: "LogToSpanEventProcessor"),
        qos: .utility
    )

    // Stored properties for Unit tests
    #if DEBUG
        public var resource: Resource?
        public var storedLastProcessedEvent: (any AgentEvent)?
        public var storedLastSentEvent: (any AgentEvent)?
    #endif


    // MARK: - Initialization

    public required init(
        with _: URL?,
        resources: AgentResources,
        debugEnabled: Bool
    ) {
        let state = Self.makeInitializationState(
            resources: resources,
            debugEnabled: debugEnabled,
            tracerProviderProvider: { OpenTelemetry.instance.tracerProvider },
            spanFlusher: { timeout in
                OTLPLogToSpanExporter.flushTracerProvider(
                    OpenTelemetry.instance.tracerProvider,
                    timeout: timeout
                )
            }
        )

        loggerProvider = state.loggerProvider

        #if DEBUG
            resource = state.resource
        #endif
    }

    package convenience init(
        with traceUrl: URL?,
        resources: AgentResources,
        debugEnabled: Bool,
        traceProcessor: OTLPTraceProcessor,
        registerLoggerProviderGlobally: Bool = true
    ) {
        self.init(
            with: traceUrl,
            resources: resources,
            debugEnabled: debugEnabled,
            tracerProvider: traceProcessor.tracerProvider,
            registerLoggerProviderGlobally: registerLoggerProviderGlobally,
            spanFlusher: { timeout in
                traceProcessor.forceFlushBufferedSpans(timeout: timeout)
            }
        )
    }

    init(
        with _: URL?,
        resources: AgentResources,
        debugEnabled: Bool,
        tracerProvider: any TracerProvider,
        registerLoggerProviderGlobally: Bool = true,
        spanFlusher: @escaping (TimeInterval?) -> ExportResult = { _ in .failure }
    ) {
        let state = Self.makeInitializationState(
            resources: resources,
            debugEnabled: debugEnabled,
            tracerProviderProvider: { tracerProvider },
            spanFlusher: spanFlusher,
            registerLoggerProviderGlobally: registerLoggerProviderGlobally
        )

        loggerProvider = state.loggerProvider

        #if DEBUG
            resource = state.resource
        #endif
    }

    private static func makeInitializationState(
        resources: AgentResources,
        debugEnabled: Bool,
        tracerProviderProvider: @escaping () -> any TracerProvider,
        spanFlusher: @escaping (TimeInterval?) -> ExportResult,
        registerLoggerProviderGlobally: Bool = true
    ) -> InitializationState {
        #if DEBUG
            var resource = Resource()
            resource.merge(with: resources)
        #endif

        let loggerProvider = makeLoggerProvider(
            agentVersion: resources.agentVersion,
            debugEnabled: debugEnabled,
            tracerProviderProvider: tracerProviderProvider,
            spanFlusher: spanFlusher
        )

        if registerLoggerProviderGlobally {
            OpenTelemetry.registerLoggerProvider(loggerProvider: loggerProvider)
        }

        #if DEBUG
            return InitializationState(loggerProvider: loggerProvider, resource: resource)
        #else
            return InitializationState(loggerProvider: loggerProvider)
        #endif
    }

    private static func makeLoggerProvider(
        agentVersion: String,
        debugEnabled: Bool,
        tracerProviderProvider: @escaping () -> any TracerProvider,
        spanFlusher: @escaping (TimeInterval?) -> ExportResult
    ) -> LoggerProvider {
        let logToSpanExporter = OTLPLogToSpanExporter(
            agentVersion: agentVersion,
            tracerProviderProvider: tracerProviderProvider,
            spanFlusher: spanFlusher
        )

        // Initialize LogRecordProcessor
        let simpleLogRecordProcessor = SimpleLogRecordProcessor(
            logRecordExporter: debugEnabled
                ? SplunkStdoutLogExporter(with: logToSpanExporter)
                : logToSpanExporter
        )

        let processors: [LogRecordProcessor] = [simpleLogRecordProcessor]

        // Initialize logger provider
        let loggerProviderBuilder = LoggerProviderBuilder()
            .with(processors: processors)

        return loggerProviderBuilder.build()
    }


    // MARK: - Events

    public func sendEvent(_ event: any AgentEvent, completion: @escaping (Bool) -> Void) {
        sendEvent(event: event, immediateProcessing: false, completion: completion)
    }

    public func sendEvent(event: any AgentEvent, immediateProcessing: Bool, completion: @escaping (Bool) -> Void) {
        #if DEBUG
            storedLastProcessedEvent = event
        #endif

        if immediateProcessing {
            processEvent(event: event, completion: completion)
        }
        else {
            backgroundQueue.async {
                self.processEvent(event: event, completion: completion)
            }
        }
    }


    #if DEBUG
        /// Enqueues work ahead of log publications made after this call.
        package func enqueueWorkForTesting(_ work: @escaping @Sendable () -> Void) {
            backgroundQueue.async(execute: work)
        }
    #endif


    // MARK: - Private methods

    private func processEvent(event: any AgentEvent, completion: @escaping (Bool) -> Void) {
        let logger = loggerProvider.get(instrumentationScopeName: event.instrumentationScope)

        // Build LogRecordBuilder from LogEvent
        let logRecordBuilder =
            logger
            .logRecordBuilder()
            .build(with: event)

        // Set observation timestamp
        _ = logRecordBuilder.setObservedTimestamp(Date())

        // Send event
        logRecordBuilder.emit()

        #if DEBUG
            storedLastSentEvent = event
        #endif

        // TODO: MRUM_AC-1062 (Post GA) - Propagate OTel exporter API errors into the Agent
        DispatchQueue.main.async {
            completion(true)
        }
    }
}
