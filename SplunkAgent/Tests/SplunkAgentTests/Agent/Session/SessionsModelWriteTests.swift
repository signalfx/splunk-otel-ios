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

/// Writes of the session list while an app observes `UserDefaults.didChangeNotification`.
final class SessionsModelWriteTests: XCTestCase {

    // MARK: - Writes and defaults observers

    /// An observer of `didChangeNotification` can read the session list during `sync()`.
    ///
    /// `UserDefaults` posts the notification on the writing thread, before `set` returns. The observer reads
    /// the session list then, as `Session.sessionId(for:)` does, and must not wait for the write.
    func testSyncDoesNotBlockObserverThatReadsSessions() {
        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: "syncObserverReadTest")
        let sessionModel = SessionsModel(storage: storage, notificationCenter: NotificationCenter()) { .available }
        sessionModel.append(Self.session(id: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", startingAgo: 0, closed: nil))

        let observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: nil
        ) { _ in
            _ = sessionModel.sessions
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        // On another thread, so a deadlock fails the test instead of stopping the test run
        let syncReturned = expectation(description: "sync() returned")
        DispatchQueue.global()
            .async {
                sessionModel.sync()
                syncReturned.fulfill()
            }

        wait(for: [syncReturned], timeout: 5)
    }

    /// A change and `sync()` made while a write is in progress are written after it, so the newest list is stored.
    func testSyncDuringWriteStoresNewestList() throws {
        let first = Self.session(id: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", startingAgo: 60, closed: true)
        let second = Self.session(id: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", startingAgo: 0, closed: nil)
        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: "syncDuringWriteTest")
        let sessionModel = SessionsModel(storage: storage, notificationCenter: NotificationCenter()) { .available }
        sessionModel.append(first)

        var hasAppended = false
        let observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: nil
        ) { _ in
            guard !hasAppended else {
                return
            }

            hasAppended = true
            sessionModel.append(second)
            sessionModel.sync()
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let syncReturned = expectation(description: "sync() returned")
        DispatchQueue.global()
            .async {
                sessionModel.sync()
                syncReturned.fulfill()
            }

        wait(for: [syncReturned], timeout: 5)
        XCTAssertEqual(try storage.read(forKey: UserDefaultsStorageTestBuilder.defaultKey) as [SessionItem]?, [first, second])
    }


    // MARK: - Sample data

    /// A session that starts a whole number of seconds ago, so its date survives the round trip through storage.
    private static func session(id: String, startingAgo seconds: TimeInterval, closed: Bool?) -> SessionItem {
        let start = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 - seconds).rounded(.down))

        return SessionItem(id: id, start: start, closed: closed)
    }
}
