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
            var isProtectedDataAvailable = false

            let sessionModel = SessionsModel(storage: storage, notificationCenter: notificationCenter) {
                isProtectedDataAvailable ? .available : .unavailable
            }
            sessionModel.append(current)
            sessionModel.sync()

            XCTAssertNil(try Self.storedSessions(in: storage))

            isProtectedDataAvailable = true
            notificationCenter.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)

            XCTAssertEqual(try Self.storedSessions(in: storage), [current])
        }

        /// While protected data is still unavailable, an availability notification keeps writes held, and a
        /// later notification checks again.
        func testEmptyReadWhileProtectedDataIsUnavailableWaitsForTheNextNotification() throws {
            let current = Self.session(id: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")
            let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: "emptyBeforeUnlockTest")
            let notificationCenter = NotificationCenter()
            var isProtectedDataAvailable = false

            let sessionModel = SessionsModel(storage: storage, notificationCenter: notificationCenter) {
                isProtectedDataAvailable ? .available : .unavailable
            }
            sessionModel.append(current)

            notificationCenter.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
            sessionModel.sync()

            XCTAssertNil(try Self.storedSessions(in: storage))

            isProtectedDataAvailable = true
            notificationCenter.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)

            XCTAssertEqual(try Self.storedSessions(in: storage), [current])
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
