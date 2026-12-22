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

/// Runs an action once, when the first span starts, after the span processors registered before it.
///
/// A test adds it to a tracer provider to make something happen between those processors' `onStart` and the
/// code that started the span.
final class SpanStartActionProcessor: SpanProcessor, @unchecked Sendable {
    let isStartRequired = true
    let isEndRequired = false

    /// Whether the action has run.
    var didRun: Bool {
        lock.withLock { action == nil }
    }

    // `@unchecked Sendable`: `lock` guards `action`.
    private let lock = NSLock()
    private var action: (() -> Void)?

    init(action: @escaping () -> Void) {
        self.action = action
    }

    func onStart(parentContext _: SpanContext?, span _: ReadableSpan) {
        let pending = lock.withLock { () -> (() -> Void)? in
            defer { action = nil }
            return action
        }

        pending?()
    }

    func onEnd(span _: ReadableSpan) {}

    func shutdown(explicitTimeout _: TimeInterval?) {}

    func forceFlush(timeout _: TimeInterval?) {}
}
