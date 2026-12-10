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

final class RemoteSessionLimitsTests: XCTestCase {

    // MARK: - Merging remote limits

    func testPositiveRemoteLimitsReplaceCurrent() throws {
        var configuration = try ConfigurationTestBuilder.buildDefault()

        configuration.mergeRemote(Self.remoteConfiguration(sessionTimeout: 60, maxSessionLength: 600))

        XCTAssertEqual(configuration.sessionTimeout, 60)
        XCTAssertEqual(configuration.maxSessionLength, 600)
    }

    func testZeroRemoteLimitsKeepTheCurrentValues() throws {
        var configuration = try ConfigurationTestBuilder.buildDefault()
        configuration.mergeRemote(Self.remoteConfiguration(sessionTimeout: 60, maxSessionLength: 600))

        configuration.mergeRemote(Self.remoteConfiguration(sessionTimeout: 0, maxSessionLength: 0))

        XCTAssertEqual(configuration.sessionTimeout, 60)
        XCTAssertEqual(configuration.maxSessionLength, 600)
    }

    func testNegativeRemoteLimitsKeepCurrent() throws {
        var configuration = try ConfigurationTestBuilder.buildDefault()
        configuration.mergeRemote(Self.remoteConfiguration(sessionTimeout: 60, maxSessionLength: 600))

        configuration.mergeRemote(Self.remoteConfiguration(sessionTimeout: -1, maxSessionLength: -14_400))

        XCTAssertEqual(configuration.sessionTimeout, 60)
        XCTAssertEqual(configuration.maxSessionLength, 600)
    }


    // MARK: - Change notification

    func testHandlerPostsOnlyWhenLimitsChange() throws {
        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: UUID().uuidString)
        let handler = try ConfigurationHandler(
            for: ConfigurationTestBuilder.buildDefault(),
            apiClient: FailingAPIClient(),
            storage: storage
        )
        let remoteData = try RawMockDataBuilder.build(mockFile: .alternativeRemoteConfiguration)

        let posts = LockedCounter()
        let observer = NotificationCenter.default.addObserver(
            forName: ConfigurationHandler.sessionLimitsDidChangeNotification,
            object: handler,
            queue: nil
        ) { _ in
            posts.increment()
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        handler.applyConfiguration(data: remoteData)

        XCTAssertEqual(handler.configuration.maxSessionLength, 111)
        XCTAssertEqual(posts.value, 1)

        handler.applyConfiguration(data: remoteData)

        XCTAssertEqual(posts.value, 1)
    }


    func testConcurrentPartialLimitUpdates() throws {
        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: UUID().uuidString)
        let handler = try ConfigurationHandler(
            for: ConfigurationTestBuilder.buildDefault(),
            apiClient: FailingAPIClient(),
            storage: storage
        )
        let encoder = JSONEncoder()
        let timeout = try encoder.encode(Self.remoteConfiguration(sessionTimeout: 60, maxSessionLength: 0))
        let maxLength = try encoder.encode(Self.remoteConfiguration(sessionTimeout: 0, maxSessionLength: 600))

        let posts = LockedCounter()
        let observer = NotificationCenter.default.addObserver(
            forName: ConfigurationHandler.sessionLimitsDidChangeNotification,
            object: handler,
            queue: nil
        ) { notification in
            // Read the configuration synchronously, as a notification consumer can do.
            guard let handler = notification.object as? ConfigurationHandler else {
                return
            }

            _ = handler.configuration
            posts.increment()
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        DispatchQueue.concurrentPerform(iterations: 32) { index in
            handler.applyConfiguration(data: index.isMultiple(of: 2) ? timeout : maxLength)
        }

        let configuration = handler.configuration
        XCTAssertEqual(configuration.sessionTimeout, 60)
        XCTAssertEqual(configuration.maxSessionLength, 600)
        XCTAssertEqual(posts.value, 2)
    }


    // MARK: - Private

    private static func remoteConfiguration(sessionTimeout: Double, maxSessionLength: Double) -> RemoteConfiguration {
        RemoteConfiguration(
            configuration: MRUMConfigurationRoot(
                mrum: MRUMConfiguration(
                    enabled: true,
                    maxSessionLength: maxSessionLength,
                    sessionTimeout: sessionTimeout
                )
            )
        )
    }

    /// Guards the notification count with a lock.
    private final class LockedCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var storedValue = 0

        var value: Int {
            lock.lock()
            defer { lock.unlock() }
            return storedValue
        }

        func increment() {
            lock.lock()
            defer { lock.unlock() }
            storedValue += 1
        }
    }
}
