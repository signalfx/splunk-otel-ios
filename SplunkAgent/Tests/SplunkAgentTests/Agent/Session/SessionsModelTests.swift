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

import SplunkCommon
import XCTest

@testable import SplunkAgent

#if os(iOS) || os(tvOS) || os(visionOS)
    import UIKit
#endif


final class SessionsModelTests: XCTestCase {

    // MARK: - Private

    private let storageKey = UserDefaultsStorageTestBuilder.defaultKey


    // MARK: - Basic logic

    func testInitialization() throws {
        // Default instance
        let defaultModel = SessionsModel()
        XCTAssertNotNil(defaultModel)

        // Customized instance
        let name = "sessionsTest"
        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: #function)
        UserDefaultsUtils.cleanItem(prefix: storage.keysPrefix, key: name)
        defer { UserDefaultsUtils.cleanItem(prefix: storage.keysPrefix, key: name) }

        let customizedModel = SessionsModel(named: name, storage: storage)
        XCTAssertNotNil(customizedModel)
        XCTAssertEqual(customizedModel.storageKey, name)

        let record = Self.wholeSecondSession(id: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", startingAgo: 0, closed: nil)
        customizedModel.append(record)
        customizedModel.sync()

        let persisted: [SessionItem]? = try storage.read(forKey: name)
        let defaultList: [SessionItem]? = try storage.read(forKey: storageKey)
        XCTAssertEqual(persisted, [record])
        XCTAssertNil(defaultList)
    }

    func testBasicLogic() {
        // We need to test the class with separate storage
        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: "sessionModelTest")
        let sessionModel = SessionsModel(storage: storage)


        // After initialization, model should be empty
        let sessions = sessionModel.sessions
        XCTAssertTrue(sessions.isEmpty)

        // Nothing was stored, so nothing was read
        XCTAssertFalse(sessionModel.didReadStoredSessions)
    }

    func testReadingStoredSessions() throws {
        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: "readStoredSessionsTest")
        // A whole second, so the date survives the round trip through storage unchanged
        let start = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        let storedSessions = [SessionItem(id: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", start: start, closed: true)]
        try storage.update(storedSessions, forKey: storageKey)

        let sessionModel = SessionsModel(storage: storage)

        XCTAssertEqual(sessionModel.sessions, storedSessions)
        XCTAssertTrue(sessionModel.didReadStoredSessions)
    }

    func testUndecodableStorageYieldsEmptyHistory() throws {
        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: "undecodableSessionsTest")

        // Data that is not a session array, stored under the sessions key
        try storage.update("not a session history", forKey: storageKey)

        // Precondition: reading the stored value as sessions must throw, so the model takes its
        // decode-failure path
        XCTAssertThrowsError(try storage.read(forKey: storageKey) as [SessionItem]?)

        let sessionModel = SessionsModel(storage: storage)

        XCTAssertTrue(sessionModel.sessions.isEmpty)
        XCTAssertFalse(sessionModel.didReadStoredSessions)
    }


    // MARK: - Storage management

    func testStorageManagement() {
        let testName = "storageManagementTest"
        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: testName)
        let sessionModel = SessionsModel(storage: storage)

        // We need add some data
        let sampleData = buildSampleData()
        sampleData.forEach(sessionModel.append)


        // Save data in storage
        sessionModel.sync()

        let keysPrefix = "\(PackageIdentifier.default).\(testName)."
        let matchedSessions = PersistentSessionsValidator.findPersistentMatches(
            with: sampleData,
            keysPrefix: keysPrefix,
            storageKey: storageKey
        )
        XCTAssertEqual(sampleData, matchedSessions)


        // Test `purge()` method
        // 96 session items should left (according to sample data)
        sessionModel.purge()
        XCTAssertEqual(sessionModel.sessions.count, 96)


        // Save new state into storage
        sessionModel.sync()

        let remainingSessions = PersistentSessionsValidator.findPersistentMatches(
            with: sampleData,
            keysPrefix: keysPrefix,
            storageKey: storageKey
        )
        XCTAssertEqual(sessionModel.sessions, remainingSessions)
    }


    // MARK: - Storage utils

    func testStorageUtils() {
        var sampleData = buildSampleData()
        let oldestItem = sampleData[0]


        // Delete items that exceed the allowed order
        // 120 session items should left
        SessionsModel.delete(exceedingOrder: 120, in: &sampleData)
        XCTAssertEqual(sampleData.count, 120)

        // Delete all outdated sessions
        let oneWeekInterval: TimeInterval = 7 * 24 * 60 * 60
        let weekAgo = Date() - oneWeekInterval
        SessionsModel.delete(before: weekAgo, in: &sampleData)

        // 14 session items should left (according to sample data)
        XCTAssertEqual(sampleData.count, 14)

        // Older items should be deleted first
        let containedItem = sampleData.first(where: { sessionItem in
            sessionItem == oldestItem
        })
        XCTAssertNil(containedItem)

        let containsOldItems = sampleData.contains { sessionItem in
            sessionItem.start < weekAgo
        }
        XCTAssertFalse(containsOldItems)
    }


    // MARK: - Stored sessions that cannot be read

    #if os(iOS) || os(tvOS) || os(visionOS)

        /// A launch that reads nothing while protected data is unavailable writes nothing over the stored list.
        ///
        /// When protected data becomes available, it reads the stored list, closes its open record and adds this
        /// run's sessions.
        func testUnreadableStorageHoldsWritesUntilProtectedDataIsAvailable() throws {
            let earlier = Self.wholeSecondSession(id: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", startingAgo: 60, closed: nil)
            let current = Self.wholeSecondSession(id: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", startingAgo: 0, closed: nil)
            let cutoff = current.start - 30

            for unlockBeforeStartup in [false, true] {
                let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: "heldWritesTest-\(unlockBeforeStartup)")
                let notificationCenter = NotificationCenter()
                let isProtectedDataAvailable = LockedValue(false)
                let sessionModel = SessionsModel(storage: storage, notificationCenter: notificationCenter) {
                    isProtectedDataAvailable.value ? .available : .unavailable
                }
                try storage.update([earlier], forKey: storageKey)

                if !unlockBeforeStartup {
                    sessionModel.prepareForSessionStartup(at: cutoff)
                    sessionModel.append(current)
                    sessionModel.sync()
                }

                XCTAssertEqual(try storage.read(forKey: storageKey) as [SessionItem]?, [earlier])

                isProtectedDataAvailable.value = true
                notificationCenter.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)

                if unlockBeforeStartup {
                    sessionModel.prepareForSessionStartup(at: cutoff)
                    sessionModel.append(current)
                    sessionModel.sync()
                }

                let closedEarlier = SessionItem(id: earlier.id, start: earlier.start, closed: true, end: cutoff)
                XCTAssertEqual(sessionModel.sessions, [closedEarlier, current])
                XCTAssertEqual(try storage.read(forKey: storageKey) as [SessionItem]?, [closedEarlier, current])
            }
        }

        /// An availability notification while protected data is still unavailable reads and writes nothing.
        func testHeldWritesStayHeldWhenStorageStillReadsNothing() throws {
            let earlier = Self.wholeSecondSession(id: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", startingAgo: 60, closed: true)
            let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: "stillUnreadableTest")
            let notificationCenter = NotificationCenter()

            let sessionModel = SessionsModel(storage: storage, notificationCenter: notificationCenter) { .unavailable }
            try storage.update([earlier], forKey: storageKey)
            sessionModel.append(Self.wholeSecondSession(id: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", startingAgo: 0, closed: nil))

            notificationCenter.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
            sessionModel.sync()

            XCTAssertEqual(try storage.read(forKey: storageKey) as [SessionItem]?, [earlier])
        }

        /// The stored value is there but does not decode once protected data is available, so the save replaces it.
        func testUndecodableStoredListReadAfterProtectedDataIsAvailableIsReplaced() throws {
            let current = Self.wholeSecondSession(id: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", startingAgo: 0, closed: nil)
            let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: "undecodableAfterUnlockTest")
            let notificationCenter = NotificationCenter()
            let isProtectedDataAvailable = LockedValue(false)

            let sessionModel = SessionsModel(storage: storage, notificationCenter: notificationCenter) {
                isProtectedDataAvailable.value ? .available : .unavailable
            }
            try storage.update("not a session history", forKey: storageKey)
            sessionModel.append(current)
            sessionModel.sync()

            isProtectedDataAvailable.value = true
            notificationCenter.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)

            XCTAssertEqual(sessionModel.sessions, [current])
            XCTAssertEqual(try storage.read(forKey: storageKey) as [SessionItem]?, [current])
        }

        /// A check of protected data that comes after the hold ended reads and writes nothing.
        ///
        /// A model made off the main thread checks protected data on the main queue. Here the availability
        /// notification ends the hold before that check runs.
        func testAvailabilityCheckAfterTheHoldEndedReadsAndWritesNothing() throws {
            let earlier = Self.wholeSecondSession(id: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", startingAgo: 60, closed: true)
            let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: "lateCheckTest")
            let historyStorage = storage.makeReadWriteAccess()
            let notificationCenter = NotificationCenter()

            // Blocking the main thread keeps the model's main-queue check waiting until the hold has ended
            let createdModel = LockedValue<SessionsModel?>(nil)
            let created = DispatchSemaphore(value: 0)
            DispatchQueue.global()
                .async {
                    createdModel.value = SessionsModel(storage: historyStorage, notificationCenter: notificationCenter) { .available }
                    created.signal()
                }
            XCTAssertEqual(created.wait(timeout: .now() + 5), .success)
            let sessionModel = try XCTUnwrap(createdModel.value)

            try storage.update([earlier], forKey: storageKey)
            notificationCenter.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
            XCTAssertEqual(sessionModel.sessions, [earlier])

            // Another launch's list, which a second read would merge and write over
            let other = Self.wholeSecondSession(id: "cccccccccccccccccccccccccccccccc", startingAgo: 30, closed: nil)
            try storage.update([other], forKey: storageKey)

            let mainQueueTurn = expectation(description: "The model's main-queue check has run.")
            DispatchQueue.main.async {
                mainQueueTurn.fulfill()
            }
            wait(for: [mainQueueTurn], timeout: 5)

            XCTAssertEqual(sessionModel.sessions, [earlier])
            XCTAssertEqual(try storage.read(forKey: storageKey) as [SessionItem]?, [other])
        }

    #endif

    /// Before the application object exists, writes wait for one more turn of the main queue.
    ///
    /// The application object does not exist yet in a SwiftUI `App.init`. If there is still none after that
    /// turn, this is not a UIKit app, and the held write goes out.
    func testHeldWritesWaitOneMainQueueTurnBeforeTheApplicationExists() throws {
        let current = Self.wholeSecondSession(id: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", startingAgo: 0, closed: nil)
        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: "notYetKnownTest")
        let stateReads = LockedValue(0)

        let sessionModel = SessionsModel(storage: storage, notificationCenter: NotificationCenter()) {
            stateReads.value += 1

            return .notYetKnown
        }
        sessionModel.append(current)
        sessionModel.sync()

        XCTAssertEqual(stateReads.value, 1)
        XCTAssertNil(try storage.read(forKey: storageKey) as [SessionItem]?)

        let mainQueueTurn = expectation(description: "The model's second check has run.")
        DispatchQueue.main.async {
            mainQueueTurn.fulfill()
        }
        wait(for: [mainQueueTurn], timeout: 5)

        XCTAssertEqual(stateReads.value, 2)
        XCTAssertEqual(try storage.read(forKey: storageKey) as [SessionItem]?, [current])
    }

    /// Reading nothing while protected data is available means nothing is stored, as at a first launch.
    func testEmptyReadWithProtectedDataAvailableWritesAtOnce() throws {
        let current = Self.wholeSecondSession(id: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", startingAgo: 0, closed: nil)
        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: "firstLaunchTest")

        let sessionModel = SessionsModel(storage: storage, notificationCenter: NotificationCenter()) { .available }
        sessionModel.append(current)
        sessionModel.sync()

        XCTAssertEqual(try storage.read(forKey: storageKey) as [SessionItem]?, [current])
    }

    /// A stored value that does not decode never becomes readable, so the next save replaces it.
    func testUndecodableStoredListIsReplacedAtOnce() throws {
        let current = Self.wholeSecondSession(id: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", startingAgo: 0, closed: nil)
        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: "undecodableReplacedTest")
        try storage.update("not a session history", forKey: storageKey)

        let sessionModel = SessionsModel(storage: storage, notificationCenter: NotificationCenter()) { .unavailable }
        sessionModel.append(current)
        sessionModel.sync()

        XCTAssertEqual(try storage.read(forKey: storageKey) as [SessionItem]?, [current])
    }


    // MARK: - Sample data

    /// A session that starts a whole number of seconds ago, so its date survives the round trip through storage.
    private static func wholeSecondSession(id: String, startingAgo seconds: TimeInterval, closed: Bool?) -> SessionItem {
        let start = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 - seconds).rounded(.down))

        return SessionItem(id: id, start: start, closed: closed)
    }

    private func buildSampleData() -> [SessionItem] {
        // 1.5 Months ago
        let startAgoInterval: TimeInterval = 4_017_600
        // 7 Hours
        let stepInterval: TimeInterval = 25_200


        var sessions: [SessionItem] = []

        // Creates sample data (150 entries with 7 hour gap)
        for index in 0 ..< 150 {
            let interval = startAgoInterval - (Double(index) * stepInterval)
            let startDate = Date() - interval

            let sessionItem = SessionItem(
                id: String.uniqueIdentifier(),
                start: startDate,
                closed: index < 149
            )

            sessions.append(sessionItem)
        }

        return sessions
    }
}
