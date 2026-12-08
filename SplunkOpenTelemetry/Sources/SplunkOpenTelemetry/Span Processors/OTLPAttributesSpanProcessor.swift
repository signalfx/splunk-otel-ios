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
import OpenTelemetryApi
import OpenTelemetrySdk
@_spi(SplunkInternal) import SplunkCommon

/// The class implements a generic span processor that adds runtime attributes to all spans.
public class OTLPAttributesSpanProcessor: SpanProcessor {

    // MARK: - Private

    private unowned let runtimeAttributes: any RuntimeAttributes
    private let activityTracker: ActivityTracker
    private let ownsSessionId: Bool


    // MARK: - SpanProcessor settings

    public let isStartRequired = true

    public let isEndRequired = false


    // MARK: - Initialization

    /// Initializes new span processor with given runtime attributes.
    ///
    /// - Parameters:
    ///   -  runtimeAttributes: An object that holds and manages runtime attributes.
    ///   -  activityTracker: An object that can track session activity.
    ///
    /// - Note: The processor itself does not own the object with runtime attributes.
    ///         So, ensuring its existence outside this span processor is always necessary.
    public convenience init(with runtimeAttributes: RuntimeAttributes, activityTracker: ActivityTracker) {
        self.init(with: runtimeAttributes, activityTracker: activityTracker, ownsSessionId: false)
    }

    /// Initializes a span processor that can reserve `session.id` and `session.previous_id` for the agent.
    ///
    /// With `ownsSessionId`, session keys come from runtime attributes or the matched network snapshot.
    /// Other values set on the builder are removed when the agent has no value. Pass `true` only for an
    /// agent's pipeline.
    package init(with runtimeAttributes: RuntimeAttributes, activityTracker: ActivityTracker, ownsSessionId: Bool) {
        self.runtimeAttributes = runtimeAttributes
        self.activityTracker = activityTracker
        self.ownsSessionId = ownsSessionId
    }


    // MARK: - SpanProcessor methods

    public func onStart(parentContext _: OpenTelemetryApi.SpanContext?, span: any OpenTelemetrySdk.ReadableSpan) {
        let startedSpan = span.toSpanData()
        let sessionKey = SessionAttributeKeys.sessionId
        let networkSession: NetworkSpanSessionSnapshot? =
            if ownsSessionId, span.instrumentationScopeInfo.name == NetworkInstrumentationConstants.instrumentationName {
                NetworkSpanSessionSnapshot.consume(spanId: span.context.spanId, spanName: span.name, startTime: startedSpan.startTime)
            }
            else {
                nil
            }

        let selectedLogSessionId = OTLPLogToSpanExporter.selectedSessionId.flatMap { id in
            startedSpan.attributes[sessionKey] == .string(id) ? id : nil
        }
        if let networkSession {
            if let sessionId = networkSession.sessionId {
                (activityTracker as? any SessionAttributedActivityTracker)?.trackActivity(at: startedSpan.startTime, sessionId: sessionId)
            }
        }
        else if let selectedLogSessionId, !selectedLogSessionId.isEmpty,
            let tracker = activityTracker as? any SessionAttributedActivityTracker
        {
            tracker.trackActivity(at: startedSpan.startTime, sessionId: selectedLogSessionId)
        }
        else if selectedLogSessionId?.isEmpty != true {
            activityTracker.trackActivity(at: startedSpan.startTime)
        }

        var attributes = runtimeAttributes.all
        if let networkSession {
            attributes.removeValue(forKey: sessionKey)
            let capturedId = networkSession.sessionId.map(AttributeValue.string)
            if startedSpan.attributes[sessionKey] != capturedId {
                span.setAttribute(key: sessionKey, value: capturedId)
            }
        }
        else if selectedLogSessionId != nil {
            attributes.removeValue(forKey: sessionKey)
        }

        inject(attributes: attributes, to: span)

        if ownsSessionId {
            // The agent owns both session keys. Remove a value that the span already holds, such as one set
            // on the span builder, unless the runtime attributes carry the key. Only a key that the span
            // holds is removed, so the usual span start (no such value) writes nothing.
            for key in SessionAttributeKeys.agentOnly where attributes[key] == nil && startedSpan.attributes[key] != nil {
                if key != sessionKey || (networkSession == nil && selectedLogSessionId == nil) {
                    span.setAttribute(key: key, value: nil)
                }
            }
        }
    }

    public func onEnd(span _: any OpenTelemetrySdk.ReadableSpan) {}

    public func shutdown(explicitTimeout _: TimeInterval?) {}

    public func forceFlush(timeout _: TimeInterval?) {}


    // MARK: - Private methods

    private func inject(attributes: [String: Any], to span: any OpenTelemetrySdk.ReadableSpan) {
        // Attributes with a type not supported in OpenTelemetry are omitted
        for (key, value) in attributes {
            if let attributeValue = AttributeValue(value) {
                // Regarding screen spans, we do not directly assign the screen name.
                // Instead, we utilize the entry that is already part of the span
                if key == "screen.name", isScreenSpan(span) {
                    continue
                }

                span.clearAndSetAttribute(key: key, value: attributeValue)
            }
        }
    }

    private func isScreenSpan(_ span: any OpenTelemetrySdk.ReadableSpan) -> Bool {
        span.name == "app.ui.navigation" || span.name == "ShowVC" || span.name == "PresentationTransition"
    }
}
