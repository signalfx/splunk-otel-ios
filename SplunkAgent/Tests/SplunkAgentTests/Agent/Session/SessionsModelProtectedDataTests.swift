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

import XCTest

@testable import SplunkAgent

#if os(iOS) || os(tvOS) || os(visionOS)
    import UIKit

    /// Held writes when nothing is stored, as for an app that runs for the first time before the first unlock.
    final class SessionsModelProtectedDataTests: XCTestCase {

        // MARK: - Empty storage and the availability notification

        /// Once protected data is available, an empty read means that nothing is stored, so this run's sessions
        /// are written.
        func testEmptyReadAfterProtectedDataBecomesAvailableWritesThisRunsSessions() throws {
            let current = Self.session(id: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")
            let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: "emptyAfterUnlockTest")
            let notificationCenter = NotificationCenter()
            let isProtectedDataAvailable = LockedValue(false)

            let sessionModel = SessionsModel(storage: storage, notificationCenter: notificationCenter) {
                isProtectedDataAvailable.value ? .available : .unavailable
            }
            sessionModel.append(current)
            sessionModel.sync()

            XCTAssertNil(try Self.storedSessions(in: storage))

            isProtectedDataAvailable.value = true
            notificationCenter.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)

            XCTAssertEqual(try Self.storedSessions(in: storage), [current])
        }

        /// While protected data is still unavailable, an availability notification keeps writes held, and a
        /// later notification checks again.
        func testEmptyReadWhileProtectedDataIsUnavailableWaitsForTheNextNotification() throws {
            let current = Self.session(id: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")
            let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: "emptyBeforeUnlockTest")
            let notificationCenter = NotificationCenter()
            let isProtectedDataAvailable = LockedValue(false)

            let sessionModel = SessionsModel(storage: storage, notificationCenter: notificationCenter) {
                isProtectedDataAvailable.value ? .available : .unavailable
            }
            sessionModel.append(current)

            notificationCenter.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
            sessionModel.sync()

            XCTAssertNil(try Self.storedSessions(in: storage))

            isProtectedDataAvailable.value = true
            notificationCenter.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)

            XCTAssertEqual(try Self.storedSessions(in: storage), [current])
        }

        func testRecoveryRetainsLiveSessionAtCapacity() throws {
            try assertRecoveryRetainsLatestSession(closingBeforeUnlock: false)
        }

        func testRecoveryRetainsClosedSessionAtCapacity() throws {
            try assertRecoveryRetainsLatestSession(closingBeforeUnlock: true)
        }

        func testRecoveryWriteAllowsLookupAndReentrantSave() throws {
            let added = Self.session(id: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")
            let earlier = SessionItem(id: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", start: added.start - 60)
            let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: #function)
            let notificationCenter = NotificationCenter()
            let isProtectedDataAvailable = LockedValue(false)
            let model = SessionsModel(storage: storage, notificationCenter: notificationCenter) {
                isProtectedDataAvailable.value ? .available : .unavailable
            }
            let session = DefaultSession(sessionsModel: model, clock: { added.start }, notificationCenter: notificationCenter)
            let key = UserDefaultsStorageTestBuilder.defaultKey
            try storage.update([earlier], forKey: key)
            let persistedKey = try XCTUnwrap(storage.keysPrefix) + key

            let didRequestSave = LockedValue(false)
            let workerFinished = DispatchSemaphore(value: 0)
            let observer = NotificationCenter.default.addObserver(
                forName: UserDefaults.didChangeNotification,
                object: UserDefaults.standard,
                queue: nil
            ) { _ in
                guard let data = UserDefaults.standard.data(forKey: persistedKey),
                    let saved = try? JSONDecoder().decode([SessionItem].self, from: data),
                    saved.first?.id == earlier.id,
                    saved.first?.end == added.start,
                    didRequestSave.setIfFalse()
                else {
                    return
                }

                // A bounded wait catches lock reentry without hanging the notification's posting thread.
                DispatchQueue.global()
                    .async {
                        defer { workerFinished.signal() }

                        XCTAssertEqual(session.sessionId(for: earlier.start), earlier.id)
                        model.append(added)
                        model.sync()
                    }
                XCTAssertEqual(workerFinished.wait(timeout: .now() + 5), .success)
            }
            defer { NotificationCenter.default.removeObserver(observer) }

            isProtectedDataAvailable.value = true
            notificationCenter.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)

            XCTAssertTrue(didRequestSave.value)
            XCTAssertEqual(model.sessions.map(\.id), [earlier.id, added.id])
            XCTAssertEqual(try Self.storedSessions(in: storage), model.sessions)
        }

        /// A clock setback can put the newest session of this run before every recovered record.
        private func assertRecoveryRetainsLatestSession(closingBeforeUnlock: Bool) throws {
            let local = Self.session(id: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")
            let archived = (1 ... SessionsModel.maxDataCapacity)
                .map {
                    SessionItem(id: String(format: "%032x", $0), start: local.start + TimeInterval($0 + 60), closed: true)
                }
            let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: "retainsLatestSession-\(closingBeforeUnlock)")
            let notificationCenter = NotificationCenter()
            let isProtectedDataAvailable = LockedValue(false)
            let clock = LockedValue(local.start)
            let model = SessionsModel(storage: storage, notificationCenter: notificationCenter) {
                isProtectedDataAvailable.value ? .available : .unavailable
            }
            try storage.update(archived, forKey: UserDefaultsStorageTestBuilder.defaultKey)
            let session = DefaultSession(
                sessionsModel: model,
                allowBackgroundSessionCreation: true,
                clock: { clock.value },
                idGenerator: { local.id },
                notificationCenter: notificationCenter,
                applicationActivity: { .active },
                scheduleDeadline: { _, _ in nil }
            )
            session.activate()
            if closingBeforeUnlock {
                clock.value = local.start + 1
                session.applicationWillTerminate()
            }

            XCTAssertEqual(session.currentSessionId, local.id)
            XCTAssertEqual(try Self.storedSessions(in: storage), archived)

            isProtectedDataAvailable.value = true
            notificationCenter.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)

            let recovered = model.sessions
            XCTAssertEqual(recovered.count, SessionsModel.maxDataCapacity)
            XCTAssertEqual(recovered.dropFirst().map(\.id), archived.dropFirst().map(\.id))
            let retained = try XCTUnwrap(recovered.first(where: { $0.id == local.id }))
            XCTAssertEqual(retained.start, local.start)
            XCTAssertEqual(retained.end, closingBeforeUnlock ? local.start + 1 : nil)
            XCTAssertEqual(session.sessionId(for: local.start), local.id)
            XCTAssertEqual(try Self.storedSessions(in: storage), recovered)
        }


        // MARK: - Sample data

        /// A session that starts now, in a whole second, so its date survives the round trip through storage.
        private static func session(id: String) -> SessionItem {
            let start = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))

            return SessionItem(id: id, start: start, closed: nil)
        }

        private static func storedSessions(in storage: KeyValueStorage) throws -> [SessionItem]? {
            try storage.read(forKey: UserDefaultsStorageTestBuilder.defaultKey)
        }
    }
#endif
