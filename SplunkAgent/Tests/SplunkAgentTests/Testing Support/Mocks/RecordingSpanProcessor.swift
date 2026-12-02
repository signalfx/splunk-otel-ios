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

/// Records ended spans, and the session ID that a reader reports when each span starts.
final class RecordingSpanProcessor: SpanProcessor {
    let isStartRequired = true
    let isEndRequired = true

    private let sessionIdReader: () -> String?

    private(set) var sessionIdsAtStart: [String?] = []
    private(set) var endedSpans: [SpanData] = []

    init(sessionIdReader: @escaping () -> String? = { nil }) {
        self.sessionIdReader = sessionIdReader
    }

    func spans(named name: String) -> [SpanData] {
        endedSpans.filter { $0.name == name }
    }

    func onStart(parentContext _: SpanContext?, span _: ReadableSpan) {
        sessionIdsAtStart.append(sessionIdReader())
    }

    func onEnd(span: ReadableSpan) {
        endedSpans.append(span.toSpanData())
    }

    func shutdown(explicitTimeout _: TimeInterval?) {}

    func forceFlush(timeout _: TimeInterval?) {}
}
