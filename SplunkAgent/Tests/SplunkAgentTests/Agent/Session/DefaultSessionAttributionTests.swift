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

import SplunkCommon
import XCTest

@testable import SplunkAgent

/// Covers `sessionId(for:)`, the historical lookup that Session Replay and crash reports use.
///
/// Ordinary telemetry does not go through this path: a span is stamped with the current session ID
/// when it is created.
final class DefaultSessionAttributionTests: XCTestCase {

    /// A record written by an older agent recorded `closed` with no end, so its close time is unknown.
    ///
    /// As in earlier versions, it covers timestamps up to its maximum length, so data of that run, such as
    /// a pending Session Replay chunk, keeps its session after an update.
    func testLegacyClosedRecordNoEndCoversMaximumLength() throws {
        let base = Date()
        let legacy = SessionItem(id: "legacy", start: base, closed: true, end: nil)
        let session = try makeLookupSession(storing: [legacy], named: #function)

        XCTAssertEqual(session.sessionId(for: base), "legacy")
        XCTAssertEqual(session.sessionId(for: base + 1), "legacy")
        XCTAssertNil(session.sessionId(for: base + session.maxSessionLength + DefaultSession.deadlineTolerance + 1))
    }

    func testHistoricalLookupCoversOrdinaryDeadlineRetryLeeway() throws {
        let base = Date().addingTimeInterval(-20_000)
        let session = try makeLookupSession(storing: [SessionItem(id: "legacy", start: base, closed: true)], named: #function)
        let deadline = base + session.maxSessionLength

        XCTAssertEqual(session.sessionId(for: deadline + 1.050), "legacy")
        XCTAssertNil(session.sessionId(for: deadline + 1.200))
    }

    func testReplayMillisecondKeepsEndpointPreference() throws {
        let start = Date().addingTimeInterval(-60)
        let left = SessionItem(id: "left", start: start - 1, closed: true, end: start + 0.0001)
        let middle = SessionItem(id: "middle", start: start + 0.0002, closed: true, end: start + 0.0006)
        let right = SessionItem(id: "right", start: start + 0.0008, closed: true, end: start + 0.0011)
        let bucket = start ..< (start + 0.001)

        let coveringStart = try makeLookupSession(storing: [middle, left], named: #function + "Start")
        XCTAssertEqual(coveringStart.sessionId(overlapping: bucket), "left")

        let coveringEnd = try makeLookupSession(storing: [middle, right, left], named: #function + "End")
        XCTAssertEqual(coveringEnd.sessionId(overlapping: bucket), "right")
    }

    /// A record with no end covers its maximum length only until the next session starts.
    ///
    /// Sessions do not overlap, so a time after that next session ended is in a gap, not in the older session.
    func testRecordWithoutEndEndsWhereTheNextSessionStarts() throws {
        let base = Date()
        let legacy = SessionItem(id: "legacy", start: base, closed: true, end: nil)
        let newer = SessionItem(id: "newer", start: base + 600, closed: true, end: base + 900)

        for ordering in [[legacy, newer], [newer, legacy]] {
            let session = try makeLookupSession(storing: ordering, named: #function + "\(ordering.map(\.id))")

            XCTAssertEqual(session.sessionId(for: base + 300), "legacy")
            XCTAssertEqual(session.sessionId(for: base + 600), "newer")
            XCTAssertEqual(session.sessionId(for: base + 900), "newer")
            XCTAssertNil(session.sessionId(for: base + 1_200))
        }
    }

    /// An open record with no deadline is a different case: it may still cover a genuine
    /// previous-process crash, bounded by the maximum session length.
    func testLegacyOpenRecordAttributesWithinMaximum() throws {
        let base = Date().addingTimeInterval(-60)
        let open = SessionItem(id: "open", start: base)
        let cutoff = base + 30
        let storage = try UserDefaultsStorageTestBuilder.buildCleanStorage(named: #function, storing: [open])
        let model = SessionsModel(storage: storage)
        model.prepareForSessionStartup(at: cutoff)
        model.sync()

        let session = DefaultSession(
            sessionsModel: SessionsModel(storage: storage),
            clock: { cutoff + 10 },
            applicationActivity: { .inactive },
            scheduleDeadline: { _, _ in nil }
        )
        XCTAssertNil(session.currentSessionId)
        XCTAssertEqual(session.sessionId(for: cutoff - 1), "open")
        XCTAssertEqual(session.sessionId(for: cutoff), "open")
        XCTAssertNil(session.sessionId(for: cutoff + 1))
        XCTAssertNil(session.sessionId(overlapping: (cutoff + 1) ..< (cutoff + 1.001)))
    }

    /// The lookup resolves the session for one timestamp, so it must not depend on how the stored
    /// history happens to be ordered. `delete(exceedingOrder:)` and existing tests rely on the
    /// stored array staying in insertion order, so the lookup cannot reorder it.
    func testHistoricalLookupPicksNewestCovering() throws {
        let base = Date()
        let older = SessionItem(id: "older", start: base, closed: true, end: base + 300)
        let newer = SessionItem(id: "newer", start: base + 100, closed: true, end: base + 400)
        let timestamp = base + 200

        // Both cover the timestamp; the newer one must win from either stored order.
        for ordering in [[older, newer], [newer, older]] {
            let session = try makeLookupSession(storing: ordering, named: #function + "\(ordering.map(\.id))")

            XCTAssertEqual(session.sessionId(for: timestamp), "newer")
        }
    }

    func testHistoricalLookupNilWhenNoCoveringSession() throws {
        let base = Date()
        let closed = SessionItem(id: "closed", start: base, closed: true, end: base + 10)
        let session = try makeLookupSession(storing: [closed], named: #function)

        XCTAssertEqual(session.sessionId(for: base + 5), "closed")
        XCTAssertNil(session.sessionId(for: base - 1))
        XCTAssertNil(session.sessionId(for: base + 3_600))
    }

    func testHistoricalLookupStableAcrossShuffle() throws {
        let base = Date()
        let items = (0 ..< 40)
            .map { index in
                SessionItem(
                    id: "session-\(index)",
                    start: base + Double(index) * 10,
                    closed: true,
                    end: base + Double(index) * 10 + 5
                )
            }

        // Every record's own window resolves to itself, whatever order the history is stored in.
        for attempt in 0 ..< 5 {
            let session = try makeLookupSession(storing: items.shuffled(), named: #function + "\(attempt)")

            for item in items {
                XCTAssertEqual(session.sessionId(for: item.start + 1), item.id)
            }
        }
    }

    /// Builds a session whose store is pre-seeded, standing in for history left by an earlier run.
    private func makeLookupSession(
        storing items: [SessionItem],
        named: String
    ) throws -> DefaultSession {
        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: named)
        let model = SessionsModel(storage: storage)
        items.forEach(model.append)
        model.sync()

        return DefaultSession(
            sessionsModel: model,
            clock: { Date() },
            applicationActivity: { .inactive },
            scheduleDeadline: { _, _ in nil }
        )
    }

    /// A non-optional new field would wipe every existing record.
    ///
    /// `SessionsModel` stores the whole array under one key with no schema version, and `read()`
    /// returns an empty array on any decode failure, so a decode break takes prior-process crash
    /// attribution with it.
    func testOldRecordsWithoutDeadlineDecode() {
        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: #function)
        let start = Date().addingTimeInterval(-120)

        // Exactly the shape an older agent version wrote: no `end` field at all.
        let legacyJSON = """
            [{"id":"legacy-session","start":\(start.timeIntervalSinceReferenceDate)}]
            """
        let storageKey = "\(PackageIdentifier.default).\(#function).\(UserDefaultsStorageTestBuilder.defaultKey)"
        UserDefaults.standard.set(Data(legacyJSON.utf8), forKey: storageKey)
        defer { UserDefaults.standard.removeObject(forKey: storageKey) }

        // The model reads the legacy bytes through the storage, as the agent does at launch.
        let model = SessionsModel(storage: storage)
        XCTAssertEqual(model.sessions.map(\.id), ["legacy-session"])
        XCTAssertNil(model.sessions.first?.end)

        model.sync()

        let reloaded = SessionsModel(storage: storage)
        XCTAssertEqual(reloaded.sessions.map(\.id), ["legacy-session"])
    }
}
