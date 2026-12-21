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
import SplunkCommon
import XCTest

@testable import SplunkNetworkMonitor

final class NetworkMonitorDeterministicTests: XCTestCase {

    func testQueuedPathUpdateSurvivesOwnerReleaseBeforeStopCompletes() {
        let pathProvider = ControllablePathProvider()
        let radioProvider = ControllableRadioProvider(currentRadioType: nil)
        let dateProvider = IncrementingDateProvider()
        let monitor = NetworkMonitor(
            pathProvider: pathProvider,
            radioProvider: radioProvider,
            dateProvider: dateProvider.next
        )
        let delivered = expectation(description: "Queued path change delivered")
        let providerStopped = expectation(description: "Path provider stopped")
        let completed = expectation(description: "Stop completed")
        pathProvider.onStop = { providerStopped.fulfill() }
        monitor.statusChangeHandler = { [weak monitor] _, _, _ in
            XCTAssertNil(monitor?.sharedState)
            delivered.fulfill()
        }
        pathProvider.onStart = {
            var owner: NetworkMonitorSharedState? = NetworkMonitorSharedState()
            monitor.sharedState = owner
            pathProvider.emit(NetworkPathUpdate(isConnected: false, connectionType: .unavailable))
            pathProvider.emit(NetworkPathUpdate(isConnected: true, connectionType: .wifi))
            monitor.stopDetectionWithCompletion { completed.fulfill() }
            owner = nil
        }

        monitor.startDetection()
        wait(for: [delivered, providerStopped, completed], timeout: 2, enforceOrder: true)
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

        startAndAssertInitialCellularChange(
            pathProvider: pathProvider,
            radioProvider: radioProvider,
            monitor: monitor,
            observations: observations
        )

        let staleCallback = stopAndRestartDetection(
            pathProvider: pathProvider,
            radioProvider: radioProvider,
            monitor: monitor
        )

        assertRestartRadioNotificationAndPathBaselineAreIgnoredUntilNextChange(
            staleCallback: staleCallback,
            radioProvider: radioProvider,
            scheduler: scheduler,
            monitor: monitor,
            observations: observations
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

    func testConcurrentRadioAndPathCallbacksRemainConsistentUnderStress() {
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

        let started = expectation(description: "Path provider started")
        let radioStarted = expectation(description: "Radio provider started")
        pathProvider.onStart = { started.fulfill() }
        radioProvider.onStart = { radioStarted.fulfill() }
        monitor.startDetection()
        wait(for: [started, radioStarted], timeout: 1)
        pathProvider.emit(NetworkPathUpdate(isConnected: false, connectionType: .unavailable))
        monitor.waitForPendingEvents()

        DispatchQueue.concurrentPerform(iterations: 128) { index in
            if index.isMultiple(of: 2) {
                radioProvider.currentRadioType = index.isMultiple(of: 4) ? "LTE (4G)" : "NR (5G Standalone)"
                radioProvider.notifyChange()
            }
            else {
                let update =
                    index.isMultiple(of: 3)
                    ? NetworkPathUpdate(isConnected: true, connectionType: .wifi)
                    : NetworkPathUpdate(isConnected: true, connectionType: .cellular)
                pathProvider.emit(update)
            }
        }
        XCTAssertEqual(scheduler.scheduledChangeCount, 64)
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
                    return observation.radioType == "LTE (4G)" || observation.radioType == "NR (5G Standalone)"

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
            let stop = monitor.stopDetection
            stop()
            stopReturned.fulfill()
        }
        let stopResult = XCTWaiter.wait(for: [stopReturned], timeout: 1)

        callbackGate.signal()
        XCTAssertEqual(stopResult, .completed)
        monitor.waitForPendingEvents()
    }

    private func assertRestartRadioNotificationAndPathBaselineAreIgnoredUntilNextChange(
        staleCallback: (NetworkPathUpdate) -> Void,
        radioProvider: ControllableRadioProvider,
        scheduler: ControllableRadioChangeScheduler,
        monitor: NetworkMonitor,
        observations: NetworkObservationRecorder
    ) {
        staleCallback(NetworkPathUpdate(isConnected: true, connectionType: .cellular))
        radioProvider.currentRadioType = "NR (5G Standalone)"
        radioProvider.notifyChange()
        scheduler.waitForScheduledChange()
        scheduler.runNext()
        monitor.waitForPendingEvents()
        let cellularLTE = NetworkObservation(isConnected: true, connectionType: .cellular, radioType: "LTE (4G)")
        XCTAssertEqual(observations.values, [cellularLTE])
    }

    private func startAndAssertInitialCellularChange(
        pathProvider: ControllablePathProvider,
        radioProvider: ControllableRadioProvider,
        monitor: NetworkMonitor,
        observations: NetworkObservationRecorder
    ) {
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
    }

    private func stopAndRestartDetection(
        pathProvider: ControllablePathProvider,
        radioProvider: ControllableRadioProvider,
        monitor: NetworkMonitor
    ) -> (NetworkPathUpdate) -> Void {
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
        return staleCallback
    }
}

private final class NetworkMonitorSharedState: AgentSharedState {
    let sessionId = "test-session"
    let agentVersion = "test-version"

    func applicationState(for _: Date) -> String? {
        nil
    }
}
