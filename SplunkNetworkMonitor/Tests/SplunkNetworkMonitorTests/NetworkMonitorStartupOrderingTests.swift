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
final class NetworkMonitorStartupOrderingTests: XCTestCase {

    func testQueuedRadioChangeDoesNotSuppressWiFiTransition() {
        let pathProvider = ControllablePathProvider()
        let radioProvider = ControllableRadioProvider(currentRadioType: "LTE (4G)")
        let observations = NetworkObservationRecorder()
        let updatesQueued = expectation(description: "Radio and Wi-Fi updates queued")
        // The providers deliver these callbacks and advance the clock on the monitor queue.
        var now = Date(timeIntervalSinceReferenceDate: 1_000)
        let monitor = NetworkMonitor(
            pathProvider: pathProvider,
            radioProvider: radioProvider,
            scheduleRadioChange: { queue, work in
                let deliverUpdates = DispatchWorkItem {
                    now.addTimeInterval(0.1)
                    radioProvider.currentRadioType = "HSDPA (3G)"
                    work()
                    now.addTimeInterval(0.01)
                    pathProvider.emit(NetworkPathUpdate(isConnected: true, connectionType: .wifi))
                    // By processing time the subtype has changed, only 1 ms after Wi-Fi receipt.
                    now.addTimeInterval(0.001)
                    radioProvider.currentRadioType = "NR (5G Standalone)"
                    updatesQueued.fulfill()
                }
                queue.async(execute: deliverUpdates)
            },
            dateProvider: { now }
        )
        monitor.statusChangeHandler = observations.callbackHandler()
        pathProvider.updateDuringStart = NetworkPathUpdate(isConnected: true, connectionType: .cellular)
        radioProvider.onStart = { radioProvider.notifyChange() }

        monitor.startDetection()
        wait(for: [updatesQueued], timeout: 1)
        monitor.waitForPendingEvents()

        XCTAssertEqual(
            observations.values,
            [
                NetworkObservation(isConnected: true, connectionType: .cellular, radioType: "HSDPA (3G)"),
                NetworkObservation(isConnected: true, connectionType: .wifi, radioType: nil)
            ]
        )
    }

    func testQueuedPathUpdatesUseCallbackReceiptTime() {
        let pathProvider = ControllablePathProvider()
        let radioProvider = ControllableRadioProvider(currentRadioType: "LTE (4G)")
        let observations = NetworkObservationRecorder()
        // The startup hook and the monitor's clock reads run on the monitor queue.
        var now = Date(timeIntervalSinceReferenceDate: 1_000)
        let monitor = NetworkMonitor(pathProvider: pathProvider, radioProvider: radioProvider, dateProvider: { now })
        monitor.statusChangeHandler = observations.callbackHandler()
        pathProvider.onStart = {
            pathProvider.emit(NetworkPathUpdate(isConnected: true, connectionType: .wifi))
            now.addTimeInterval(0.01)
            pathProvider.emit(NetworkPathUpdate(isConnected: true, connectionType: .cellular))
            now.addTimeInterval(0.01)
            pathProvider.emit(NetworkPathUpdate(isConnected: true, connectionType: .wiredEthernet))
        }

        monitor.startDetection()
        // The first barrier waits for startup to enqueue the updates.
        monitor.waitForPendingEvents()
        monitor.waitForPendingEvents()

        XCTAssertEqual(
            observations.values,
            [
                NetworkObservation(isConnected: true, connectionType: .cellular, radioType: "LTE (4G)"),
                NetworkObservation(isConnected: true, connectionType: .wiredEthernet, radioType: nil)
            ]
        )
    }

    func testRadioAndPathUpdatesAreSerializedAcrossInitialReadRace() {
        let pathProvider = ControllablePathProvider()
        let radioProvider = ControllableRadioProvider(currentRadioType: "LTE (4G)")
        let scheduler = ControllableRadioChangeScheduler()
        let dateProvider = IncrementingDateProvider()
        let monitor = NetworkMonitor(
            pathProvider: pathProvider,
            radioProvider: radioProvider,
            scheduleRadioChange: scheduler.scheduleImmediately,
            dateProvider: dateProvider.next
        )
        let observations = NetworkObservationRecorder()
        let delivered = (1 ... 3)
            .map { index in
                expectation(description: "Network update \(index)")
            }
        monitor.statusChangeHandler = observations.callbackHandler(fulfilling: delivered)

        startWithPathThenRadioStartupCallbacks(
            pathProvider: pathProvider,
            radioProvider: radioProvider,
            monitor: monitor
        )
        XCTAssertTrue(observations.values.isEmpty)

        // Both callbacks were queued during startup: the path callback came before the radio callback.
        pathProvider.emit(NetworkPathUpdate(isConnected: true, connectionType: .wifi))
        wait(for: [delivered[0]], timeout: 2)

        // Return to cellular before changing radio technology so each transition is observable.
        pathProvider.emit(NetworkPathUpdate(isConnected: true, connectionType: .cellular))
        wait(for: [delivered[1]], timeout: 2)

        radioProvider.currentRadioType = "NR (5G Standalone)"
        radioProvider.notifyChange()
        monitor.waitForPendingEvents()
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

    func testRadioAndPathStartupCallbacksAreSerializedWhenRadioArrivesFirst() {
        let pathProvider = ControllablePathProvider()
        let radioProvider = ControllableRadioProvider(currentRadioType: "LTE (4G)")
        let scheduler = ControllableRadioChangeScheduler()
        let dateProvider = IncrementingDateProvider()
        let monitor = NetworkMonitor(
            pathProvider: pathProvider,
            radioProvider: radioProvider,
            scheduleRadioChange: scheduler.scheduleImmediately,
            dateProvider: dateProvider.next
        )
        let observations = NetworkObservationRecorder()
        monitor.statusChangeHandler = observations.callbackHandler()

        let pathStarted = expectation(description: "Path provider started")
        let radioStarted = expectation(description: "Radio provider started")
        pathProvider.onStart = { pathStarted.fulfill() }
        radioProvider.onStart = {
            radioProvider.currentRadioType = "NR (5G Standalone)"
            radioProvider.notifyChange()
            pathProvider.emit(NetworkPathUpdate(isConnected: true, connectionType: .cellular))
            radioStarted.fulfill()
        }

        monitor.startDetection()
        wait(for: [pathStarted, radioStarted], timeout: 1)
        monitor.waitForPendingEvents()

        XCTAssertTrue(observations.values.isEmpty)

        pathProvider.emit(NetworkPathUpdate(isConnected: true, connectionType: .wifi))
        monitor.waitForPendingEvents()
        XCTAssertEqual(
            observations.values,
            [NetworkObservation(isConnected: true, connectionType: .wifi, radioType: nil)]
        )
    }

    private func startWithPathThenRadioStartupCallbacks(
        pathProvider: ControllablePathProvider,
        radioProvider: ControllableRadioProvider,
        monitor: NetworkMonitor
    ) {
        let pathStarted = expectation(description: "Path provider started")
        let radioStarted = expectation(description: "Radio provider started")
        pathProvider.updateDuringStart = NetworkPathUpdate(isConnected: true, connectionType: .cellular)
        pathProvider.onStart = { pathStarted.fulfill() }
        radioProvider.onStart = {
            radioProvider.currentRadioType = "LTE (4G)"
            radioProvider.notifyChange()
            radioStarted.fulfill()
        }
        monitor.startDetection()
        wait(for: [pathStarted, radioStarted], timeout: 1)
        monitor.waitForPendingEvents()
    }
}
