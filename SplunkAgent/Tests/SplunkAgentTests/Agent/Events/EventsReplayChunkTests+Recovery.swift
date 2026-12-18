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

#if os(iOS) || os(tvOS) || os(visionOS)
    import CiscoSessionReplay
    import Foundation
    import UIKit
    import XCTest

    @testable import SplunkAgent
    @testable import SplunkOpenTelemetry


    extension EventsReplayChunkTests {

        // MARK: - Protected-data recovery

        func testReplayChunkAfterUnlockIsSentInSameRun() throws {
            let earlierStart = Date().addingTimeInterval(-60)
            let earlierId = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
            let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: #function)
            let notificationCenter = NotificationCenter()
            let isProtectedDataAvailable = LockedValue(false)
            let model = SessionsModel(storage: storage, notificationCenter: notificationCenter) {
                isProtectedDataAvailable.value ? .available : .unavailable
            }
            try storage.update([SessionItem(id: earlierId, start: earlierStart, closed: true)], forKey: UserDefaultsStorageTestBuilder.defaultKey)
            let fixture = try ReplayChunkTestFixture.build(sessionsModel: model, in: self)
            let startMs = Int(earlierStart.addingTimeInterval(30).timeIntervalSince1970 * 1_000)
            let endMs = startMs + 10
            let activityMs = startMs + 5
            let chunkStart = Date(timeIntervalSince1970: Double(startMs) / 1_000)

            XCTAssertNil(fixture.session.sessionId(for: chunkStart))
            isProtectedDataAvailable.value = true
            notificationCenter.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
            XCTAssertEqual(fixture.session.sessionId(for: chunkStart), earlierId)

            let collector = fixture.eventManager.userActivityCollector
            collector.setRecording(true)
            collector.record(at: Date(timeIntervalSince1970: Double(activityMs) / 1_000))

            let deleted = expectation(description: "The recovered chunk is accepted and deleted.")
            deleted.assertForOverFulfill = true
            fixture.module.onDelete = { _ in deleted.fulfill() }
            let module = LockedValue(fixture.module)
            DispatchQueue.global(qos: .utility)
                .async {
                    let metadata = CiscoSessionReplay.Metadata(startUnixMs: startMs, endUnixMs: endMs)
                    module.value.publish(metadata: metadata, data: Data([0x01]))
                }
            wait(for: [deleted], timeout: 5)

            let event = try XCTUnwrap(fixture.eventManager.sessionReplayProcessor.storedLastProcessedEvent as? SessionReplayDataEvent)
            let segment = try XCTUnwrap(event.attributes?["segmentMetadata"]?.description.data(using: .utf8))
            let bounds = try JSONDecoder().decode(CiscoSessionReplay.Metadata.self, from: segment)
            XCTAssertEqual(bounds.startUnixMs, startMs)
            XCTAssertEqual(bounds.endUnixMs, endMs)
            XCTAssertEqual(event.sessionId, earlierId)
            XCTAssertEqual(try SessionReplayUserActivityValidator.userActivity(of: event), [activityMs])
            XCTAssertEqual(fixture.module.deletedMetadata, [CiscoSessionReplay.Metadata(startUnixMs: startMs, endUnixMs: endMs)])
        }
    }
#endif
