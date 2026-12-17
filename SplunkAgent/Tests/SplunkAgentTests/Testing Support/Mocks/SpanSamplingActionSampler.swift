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

/// Runs an action once during sampling of the named span, before its start processors run.
///
/// The action receives the builder's attributes and can return a decision to override the delegate.
final class SpanSamplingActionSampler: Sampler {

    struct Result: Decision {
        let isSampled: Bool
        var attributes: [String: AttributeValue] = [:]
    }

    let description = "SpanSamplingActionSampler"

    var didRun: Bool {
        lock.withLock { action == nil }
    }

    private let wrappedSampler: any Sampler
    private let spanName: String
    private let lock = NSLock()
    private var action: (([String: AttributeValue]) -> (any Decision)?)?

    init(
        delegate: any Sampler,
        spanName: String,
        action: @escaping ([String: AttributeValue]) -> (any Decision)?
    ) {
        wrappedSampler = delegate
        self.spanName = spanName
        self.action = action
    }

    // Matches the OpenTelemetry Sampler protocol.
    // swiftlint:disable:next function_parameter_count
    func shouldSample(
        parentContext: SpanContext?,
        traceId: TraceId,
        name: String,
        kind: SpanKind,
        attributes: [String: AttributeValue],
        parentLinks: [SpanData.Link]
    ) -> any Decision {
        if name == spanName {
            let pending = lock.withLock {
                defer { action = nil }
                return action
            }

            if let decision = pending?(attributes) {
                return decision
            }
        }

        return wrappedSampler.shouldSample(
            parentContext: parentContext,
            traceId: traceId,
            name: name,
            kind: kind,
            attributes: attributes,
            parentLinks: parentLinks
        )
    }
}
