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

@testable import SplunkAgent

/// An indexer that keeps its indexes in memory, so a published chunk does not depend on the disk cache.
actor InMemoryEventIndexer: EventIndexer {
    nonisolated let name = "in-memory"
    private var next = 0

    var isReady: Bool {
        true
    }

    // swiftlint:disable:next async_without_await
    func prepareIndex(sessionId _: String, eventTimestamp _: Date) async throws -> Int {
        next += 1
        return next
    }

    // swiftlint:disable:next async_without_await
    func removeIndex(sessionId _: String, eventTimestamp _: Date) async throws {}
}

/// A memorizer that is not ready, so no recording event is sent for the chunk.
struct UnavailableEventMemorizer: EventMemorizer {
    let name = "unavailable"

    var isReady: Bool {
        // swiftlint:disable:next async_without_await
        get async {
            false
        }
    }

    // swiftlint:disable:next async_without_await
    func isMemorized(eventKey _: String) async throws -> Bool {
        false
    }

    // swiftlint:disable:next async_without_await
    func markAsMemorized(eventKey _: String) async throws {}

    // swiftlint:disable:next async_without_await
    func checkAndMarkIfNeeded(eventKey _: String) async throws -> Bool {
        false
    }
}

/// A session that has rotated: the current session is not the one that covered earlier timestamps.
struct CoveringAgentSession: AgentSession {
    let currentSessionId: String?
    let boundary: Date
    let sessionIdBeforeBoundary: String

    let currentSessionItem: SessionItem? = nil
    let currentSessionStart: Date? = nil
    let currentSessionLastActivity: Date? = nil
    let currentSessionSnapshot: SessionSnapshot? = nil
    let didReadStoredSessions = true

    /// The session IDs reported as having accepted telemetry, in order.
    ///
    /// Shared by all copies.
    let trackedSessionIds = LockedValue<[String]>([])

    /// Makes each append one step; `LockedValue` locks its read and its write separately.
    private let trackedSessionIdsLock = NSLock()

    func sessionId(for timestamp: Date) -> String? {
        timestamp < boundary ? sessionIdBeforeBoundary : currentSessionId
    }

    func trackActivity(at _: Date) {}

    func trackAcceptedTelemetry(forSessionId sessionId: String) {
        trackedSessionIdsLock.lock()
        defer { trackedSessionIdsLock.unlock() }
        trackedSessionIds.value.append(sessionId)
    }
}
