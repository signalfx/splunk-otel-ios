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

/// These provider tests verify callback ordering.
///
/// Real carrier and CoreTelephony behavior still requires physical-device validation.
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
        let delivered = (1 ... 3)
            .map { index in
                expectation(description: "Network update \(index)")
            }
        monitor.statusChangeHandler = observations.callbackHandler(fulfilling: delivered)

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
        monitor.statusChangeHandler = observations.callbackHandler()

        let firstStart = expectation(description: "First start")
        let firstRadioStart = expectation(description: "First radio provider start")
        pathProvider.onStart = { firstStart.fulfill() }
        radioProvider.onStart = { firstRadioStart.fulfill() }
        monitor.startDetection()
        monitor.startDetection()
        wait(for: [firstStart, firstRadioStart], timeout: 1)

        pathProvider.emit(NetworkPathUpdate(isConnected: true, connectionType: .wifi))
        monitor.waitForPendingEvents()
        pathProvider.emit(NetworkPathUpdate(isConnected: true, connectionType: .cellular))
        monitor.waitForPendingEvents()
        XCTAssertEqual(
            observations.values,
            [NetworkObservation(isConnected: true, connectionType: .cellular, radioType: "LTE (4G)")]
        )

        let stopped = expectation(description: "Detection stopped")
        pathProvider.onStop = { stopped.fulfill() }
        monitor.stopDetection()
        wait(for: [stopped], timeout: 1)
        XCTAssertEqual(pathProvider.startCount, 1)

        let staleCallback = pathProvider.handler(at: 0)
        let secondStart = expectation(description: "Restart creates one new provider session")
        let secondRadioStart = expectation(description: "Restart reattaches the radio provider")
        pathProvider.onStart = { secondStart.fulfill() }
        radioProvider.onStart = { secondRadioStart.fulfill() }
        monitor.startDetection()
        wait(for: [secondStart, secondRadioStart], timeout: 1)

        staleCallback(NetworkPathUpdate(isConnected: true, connectionType: .cellular))
        radioProvider.currentRadioType = "NR (5G Standalone)"
        radioProvider.notifyChange()
        scheduler.waitForScheduledChange()
        scheduler.runNext()
        monitor.waitForPendingEvents()
        XCTAssertEqual(
            observations.values,
            [NetworkObservation(isConnected: true, connectionType: .cellular, radioType: "LTE (4G)")]
        )

        pathProvider.emit(NetworkPathUpdate(isConnected: true, connectionType: .wifi))
        monitor.waitForPendingEvents()
        XCTAssertEqual(
            observations.values,
            [NetworkObservation(isConnected: true, connectionType: .cellular, radioType: "LTE (4G)")]
        )

        pathProvider.emit(NetworkPathUpdate(isConnected: false, connectionType: .unavailable))
        monitor.waitForPendingEvents()
        XCTAssertEqual(pathProvider.startCount, 2)
        XCTAssertEqual(
            observations.values,
            [
                NetworkObservation(isConnected: true, connectionType: .cellular, radioType: "LTE (4G)"),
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
        monitor.statusChangeHandler = observations.callbackHandler()

        let started = expectation(description: "Path provider started")
        pathProvider.onStart = { started.fulfill() }
        monitor.startDetection()
        wait(for: [started], timeout: 1)
        pathProvider.emit(NetworkPathUpdate(isConnected: false, connectionType: .unavailable))
        monitor.waitForPendingEvents()

        DispatchQueue.concurrentPerform(iterations: 128) { index in
            let update =
                index.isMultiple(of: 2)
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

    func testStopDetectionDoesNotWaitForStatusCallbackQueue() {
        let pathProvider = ControllablePathProvider()
        let radioProvider = ControllableRadioProvider(currentRadioType: nil)
        let dateProvider = IncrementingDateProvider()
        let monitor = NetworkMonitor(
            pathProvider: pathProvider,
            radioProvider: radioProvider,
            dateProvider: dateProvider.next
        )
        let pathStarted = expectation(description: "Path provider started")
        let callbackEntered = expectation(description: "Status callback entered")
        let stopReturned = expectation(description: "Stop call returned")
        let callbackGate = DispatchSemaphore(value: 0)
        let stopCallerQueue = DispatchQueue(label: "NetworkMonitorStopCaller")

        pathProvider.onStart = { pathStarted.fulfill() }
        monitor.statusChangeHandler = { _, _, _ in
            callbackEntered.fulfill()
            callbackGate.wait()
        }
        monitor.startDetection()
        wait(for: [pathStarted], timeout: 1)

        pathProvider.emit(NetworkPathUpdate(isConnected: false, connectionType: .unavailable))
        monitor.waitForPendingEvents()
        pathProvider.emit(NetworkPathUpdate(isConnected: true, connectionType: .wifi))
        wait(for: [callbackEntered], timeout: 1)

        stopCallerQueue.async {
            monitor.stopDetection()
            stopReturned.fulfill()
        }
        let stopResult = XCTWaiter.wait(for: [stopReturned], timeout: 1)

        callbackGate.signal()
        XCTAssertEqual(stopResult, .completed)
        monitor.waitForPendingEvents()
    }
}
