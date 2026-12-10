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
import XCTest

@testable import SplunkNetworkMonitor

/// These provider tests verify callback ordering. Real carrier and CoreTelephony behavior still requires physical-device validation.
final class NetworkMonitorDeterministicTests: XCTestCase {

    func testRadioAndPathUpdatesAreSerializedAcrossInitialReadRace() {
        let pathProvider = ControllablePathProvider()
        let radioProvider = ControllableRadioProvider(currentRadioType: "LTE (4G)")
        let scheduler = ControllableRadioChangeScheduler()
        let dateProvider = IncrementingDateProvider()
        let monitor = NetworkMonitor(
            pathProvider: pathProvider,
            radioProvider: radioProvider,
            scheduleRadioChange: scheduler.schedule,
            dateProvider: dateProvider.next
        )
        let observations = NetworkObservationRecorder()
        let delivered = (1 ... 3).map { index in
            expectation(description: "Network update \(index)")
        }
        let deliveryLock = NSLock()
        var deliveryCount = 0
        monitor.statusChangeHandler = { isConnected, connectionType, radioType in
            observations.append(
                NetworkObservation(
                    isConnected: isConnected,
                    connectionType: connectionType,
                    radioType: radioType
                )
            )
            deliveryLock.lock()
            deliveryCount += 1
            let expectation = deliveryCount <= delivered.count ? delivered[deliveryCount - 1] : nil
            deliveryLock.unlock()
            expectation?.fulfill()
        }

        let pathStarted = expectation(description: "Path provider started")
        let radioStarted = expectation(description: "Radio provider started")
        pathProvider.updateDuringStart = NetworkPathUpdate(isConnected: true, connectionType: .cellular)
        pathProvider.onStart = { pathStarted.fulfill() }
        radioProvider.onStart = { radioStarted.fulfill() }
        monitor.startDetection()
        wait(for: [pathStarted, radioStarted], timeout: 1)

        // The provider emitted its initial cellular result before the initial radio read was queued.
        pathProvider.emit(
            NetworkPathUpdate(isConnected: true, connectionType: .wifi)
        )
        wait(for: [delivered[0]], timeout: 2)

        // Return to cellular before changing radio technology so each transition is observable.
        pathProvider.emit(
            NetworkPathUpdate(isConnected: true, connectionType: .cellular)
        )
        wait(for: [delivered[1]], timeout: 2)

        radioProvider.currentRadioType = "NR (5G Standalone)"
        radioProvider.notifyChange()
        scheduler.waitForScheduledChange()
        scheduler.runNext()
        wait(for: [delivered[2]], timeout: 2)
        XCTAssertEqual(
            observations.values,
            [
                NetworkObservation(isConnected: true, connectionType: .wifi, radioType: nil),
                NetworkObservation(isConnected: true, connectionType: .cellular, radioType: "LTE (4G)"),
                NetworkObservation(isConnected: true, connectionType: .cellular, radioType: "NR (5G Standalone)")
            ]
        )
    }

    func testRepeatedStartStopIgnoresStaleCallbacks() {
        let pathProvider = ControllablePathProvider()
        let radioProvider = ControllableRadioProvider(currentRadioType: nil)
        let dateProvider = IncrementingDateProvider()
        let monitor = NetworkMonitor(
            pathProvider: pathProvider,
            radioProvider: radioProvider,
            dateProvider: dateProvider.next
        )
        let delivered = [
            expectation(description: "First detection emits its path change"),
            expectation(description: "Restart emits only a change after its new baseline")
        ]
        let observations = NetworkObservationRecorder()
        let deliveryLock = NSLock()
        var deliveryCount = 0
        monitor.statusChangeHandler = { isConnected, connectionType, radioType in
            observations.append(
                NetworkObservation(
                    isConnected: isConnected,
                    connectionType: connectionType,
                    radioType: radioType
                )
            )
            deliveryLock.lock()
            deliveryCount += 1
            let expectation = deliveryCount <= delivered.count ? delivered[deliveryCount - 1] : nil
            deliveryLock.unlock()
            expectation?.fulfill()
        }

        let firstStart = expectation(description: "First start")
        pathProvider.onStart = { firstStart.fulfill() }
        monitor.startDetection()
        monitor.startDetection()
        wait(for: [firstStart], timeout: 1)

        pathProvider.emit(NetworkPathUpdate(isConnected: true, connectionType: .cellular))
        pathProvider.emit(NetworkPathUpdate(isConnected: true, connectionType: .wifi))
        wait(for: [delivered[0]], timeout: 2)

        let stopped = expectation(description: "Detection stopped")
        pathProvider.onStop = { stopped.fulfill() }
        monitor.stopDetection()
        wait(for: [stopped], timeout: 1)
        XCTAssertEqual(pathProvider.startCount, 1)

        let staleCallback = pathProvider.handler(at: 0)
        let secondStart = expectation(description: "Restart creates one new provider session")
        pathProvider.onStart = { secondStart.fulfill() }
        monitor.startDetection()
        wait(for: [secondStart], timeout: 1)

        staleCallback(NetworkPathUpdate(isConnected: true, connectionType: .cellular))
        pathProvider.emit(NetworkPathUpdate(isConnected: true, connectionType: .wifi))
        pathProvider.emit(NetworkPathUpdate(isConnected: false, connectionType: .unavailable))

        wait(for: [delivered[1]], timeout: 2)
        XCTAssertEqual(pathProvider.startCount, 2)
        XCTAssertEqual(
            observations.values,
            [
                NetworkObservation(isConnected: true, connectionType: .wifi, radioType: "LTE (4G)"),
                NetworkObservation(isConnected: false, connectionType: .unavailable, radioType: nil)
            ]
        )
    }

    func testConcurrentPathCallbacksRemainConsistentUnderStress() {
        let pathProvider = ControllablePathProvider()
        let radioProvider = ControllableRadioProvider(currentRadioType: "LTE (4G)")
        let dateProvider = IncrementingDateProvider()
        let monitor = NetworkMonitor(
            pathProvider: pathProvider,
            radioProvider: radioProvider,
            dateProvider: dateProvider.next
        )
        let observations = NetworkObservationRecorder()
        monitor.statusChangeHandler = { isConnected, connectionType, radioType in
            observations.append(
                NetworkObservation(
                    isConnected: isConnected,
                    connectionType: connectionType,
                    radioType: radioType
                )
            )
        }

        monitor.startDetection()
        pathProvider.emit(NetworkPathUpdate(isConnected: false, connectionType: .unavailable))
        monitor.waitForPendingEvents()

        DispatchQueue.concurrentPerform(iterations: 128) { index in
            let update = index.isMultiple(of: 2)
                ? NetworkPathUpdate(isConnected: true, connectionType: .wifi)
                : NetworkPathUpdate(isConnected: true, connectionType: .cellular)
            pathProvider.emit(update)
        }
        monitor.waitForPendingEvents()

        let delivered = observations.values
        XCTAssertFalse(delivered.isEmpty)
        XCTAssertTrue(delivered.allSatisfy(\.isConnected))
        XCTAssertTrue(
            delivered.allSatisfy { observation in
                switch observation.connectionType {
                case .wifi:
                    return observation.radioType == nil
                case .cellular:
                    return observation.radioType == "LTE (4G)"
                default:
                    return false
                }
            }
        )
    }
}

private struct NetworkObservation: Equatable {
    let isConnected: Bool
    let connectionType: ConnectionType
    let radioType: String?
}

private final class NetworkObservationRecorder {
    private let lock = NSLock()
    private var storedValues: [NetworkObservation] = []

    var values: [NetworkObservation] {
        lock.lock()
        defer { lock.unlock() }
        return storedValues
    }

    func append(_ observation: NetworkObservation) {
        lock.lock()
        storedValues.append(observation)
        lock.unlock()
    }
}

private final class IncrementingDateProvider {
    private let lock = NSLock()
    private var nextDate = Date(timeIntervalSinceReferenceDate: 1_000)

    func next() -> Date {
        lock.lock()
        defer { lock.unlock() }
        let date = nextDate
        nextDate = nextDate.addingTimeInterval(0.01)
        return date
    }
}

private final class ControllablePathProvider: NetworkMonitorPathProviding {
    private let lock = NSLock()
    private var handlers: [(NetworkPathUpdate) -> Void] = []
    private var storedStartCount = 0
    private var startHandler: (() -> Void)?
    private var stopHandler: (() -> Void)?
    private var storedUpdateDuringStart: NetworkPathUpdate?

    var updateDuringStart: NetworkPathUpdate? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storedUpdateDuringStart
        }
        set {
            lock.lock()
            storedUpdateDuringStart = newValue
            lock.unlock()
        }
    }

    var onStart: (() -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return startHandler
        }
        set {
            lock.lock()
            startHandler = newValue
            lock.unlock()
        }
    }

    var onStop: (() -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return stopHandler
        }
        set {
            lock.lock()
            stopHandler = newValue
            lock.unlock()
        }
    }

    var startCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return storedStartCount
    }

    func start(on queue: DispatchQueue, updateHandler: @escaping (NetworkPathUpdate) -> Void) {
        lock.lock()
        handlers.append(updateHandler)
        storedStartCount += 1
        let updateDuringStart = storedUpdateDuringStart
        storedUpdateDuringStart = nil
        let callback = startHandler
        startHandler = nil
        lock.unlock()
        if let updateDuringStart {
            updateHandler(updateDuringStart)
        }
        callback?()
    }

    func stop() {
        lock.lock()
        let callback = stopHandler
        stopHandler = nil
        lock.unlock()
        callback?()
    }

    func emit(_ update: NetworkPathUpdate) {
        let callback = handler(at: startCount - 1)
        callback(update)
    }

    func handler(at index: Int) -> (NetworkPathUpdate) -> Void {
        lock.lock()
        defer { lock.unlock() }
        return handlers[index]
    }
}

private final class ControllableRadioProvider: NetworkMonitorRadioProviding {
    private let lock = NSLock()
    private var storedCurrentRadioType: String?
    private var changeHandler: (() -> Void)?
    private var startHandler: (() -> Void)?

    init(currentRadioType: String?) {
        storedCurrentRadioType = currentRadioType
    }

    var onStart: (() -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return startHandler
        }
        set {
            lock.lock()
            startHandler = newValue
            lock.unlock()
        }
    }

    var currentRadioType: String? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storedCurrentRadioType
        }
        set {
            lock.lock()
            storedCurrentRadioType = newValue
            lock.unlock()
        }
    }

    func start(onChange: @escaping () -> Void) {
        lock.lock()
        changeHandler = onChange
        let callback = startHandler
        startHandler = nil
        lock.unlock()
        callback?()
    }

    func stop() {
        lock.lock()
        changeHandler = nil
        lock.unlock()
    }

    func notifyChange() {
        lock.lock()
        let callback = changeHandler
        lock.unlock()
        callback?()
    }
}

private final class ControllableRadioChangeScheduler {
    private let lock = NSLock()
    private var pendingChanges: [() -> Void] = []
    private var scheduleExpectation: XCTestExpectation?

    func schedule(on queue: DispatchQueue, work: @escaping () -> Void) {
        lock.lock()
        pendingChanges.append(work)
        let expectation = scheduleExpectation
        scheduleExpectation = nil
        lock.unlock()
        expectation?.fulfill()
    }

    func waitForScheduledChange() {
        lock.lock()
        if !pendingChanges.isEmpty {
            lock.unlock()
            return
        }
        let expectation = XCTestExpectation(description: "Radio change scheduled")
        scheduleExpectation = expectation
        lock.unlock()
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 1), .completed)
    }

    func runNext() {
        lock.lock()
        let work = pendingChanges.removeFirst()
        lock.unlock()
        work()
    }
}
