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

struct NetworkObservation: Equatable {
    let isConnected: Bool
    let connectionType: ConnectionType
    let radioType: String?
}

final class NetworkObservationRecorder {
    private let lock = NSLock()
    private var storedValues: [NetworkObservation] = []

    var values: [NetworkObservation] {
        lock.lock()
        defer { lock.unlock() }
        return storedValues
    }

    func callbackHandler(fulfilling expectations: [XCTestExpectation] = []) -> NetworkMonitor.NetworkStatusChangeHandler {
        { [weak self] isConnected, connectionType, radioType in
            guard let self else {
                return
            }

            let observation = NetworkObservation(
                isConnected: isConnected,
                connectionType: connectionType,
                radioType: radioType
            )
            let index = append(observation) - 1
            guard expectations.indices.contains(index) else {
                return
            }

            expectations[index].fulfill()
        }
    }

    private func append(_ observation: NetworkObservation) -> Int {
        lock.lock()
        defer { lock.unlock() }
        storedValues.append(observation)
        return storedValues.count
    }
}

final class IncrementingDateProvider {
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

final class ControllablePathProvider: NetworkMonitorPathProviding {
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

    func start(on _: DispatchQueue, updateHandler: @escaping (NetworkPathUpdate) -> Void) {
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

final class ControllableRadioProvider: NetworkMonitorRadioProviding {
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

final class ControllableRadioChangeScheduler {
    private let lock = NSLock()
    private var pendingChanges: [() -> Void] = []
    private var scheduleExpectation: XCTestExpectation?
    private var storedScheduledChangeCount = 0

    var scheduledChangeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return storedScheduledChangeCount
    }

    func schedule(on _: DispatchQueue, work: @escaping () -> Void) {
        lock.lock()
        pendingChanges.append(work)
        let expectation = scheduleExpectation
        scheduleExpectation = nil
        lock.unlock()
        expectation?.fulfill()
    }

    func scheduleImmediately(on _: DispatchQueue, work: @escaping () -> Void) {
        lock.lock()
        storedScheduledChangeCount += 1
        lock.unlock()
        work()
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
