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

import Foundation
internal import OpenTelemetryApi
import SplunkCommon

// MARK: - Public

/// Represents the type of network connection available to the device.
public enum ConnectionType: String {
    case wifi
    case cellular
    case wiredEthernet
    case vpn
    case other
    case unavailable
}

public class NetworkMonitor {

    // MARK: - Private

    private let queue = DispatchQueue(label: "NetworkMonitorQueue")
    private let queueKey = DispatchSpecificKey<Bool>()
    private let pathProvider: NetworkMonitorPathProviding
    private let radioProvider: NetworkMonitorRadioProviding
    private let scheduleRadioChange: (DispatchQueue, @escaping () -> Void) -> Void
    private let dateProvider: () -> Date

    private var networkChangeEvent = NetworkMonitorEvent(
        timestamp: Date(),
        isConnected: false,
        connectionType: .unavailable,
        radioType: nil
    )
    private var previousChangeEvent = NetworkMonitorEvent(
        timestamp: Date(),
        isConnected: false,
        connectionType: .unavailable,
        radioType: nil
    )
    private var isInitialEvent = true
    private var isDetecting = false
    private var detectionGeneration = 0

    private var destination: NetworkMonitorDestination = OTelDestination()


    // MARK: - Public

    /// The agent state used to enrich telemetry while the state is available.
    public weak var sharedState: AgentSharedState?

    /// Shared instance of NetworkMonitor for singleton access.
    public static let shared = NetworkMonitor()

    /// An optional callback for network changes.
    public typealias NetworkStatusChangeHandler = (
        _ isConnected: Bool,
        _ connectionType: ConnectionType,
        _ radioType: String?
    ) -> Void

    public var statusChangeHandler: NetworkStatusChangeHandler?


    // MARK: - Initialization

    public required init() {
        pathProvider = NWPathMonitorProvider()
        radioProvider = SystemNetworkMonitorRadioProvider()
        scheduleRadioChange = { queue, work in
            queue.asyncAfter(deadline: .now() + 0.1, execute: work)
        }
        dateProvider = { Date() }
        queue.setSpecific(key: queueKey, value: true)
    }

    init(
        pathProvider: NetworkMonitorPathProviding,
        radioProvider: NetworkMonitorRadioProviding,
        scheduleRadioChange: @escaping (DispatchQueue, @escaping () -> Void) -> Void = { queue, work in
            queue.asyncAfter(deadline: .now() + 0.1, execute: work)
        },
        dateProvider: @escaping () -> Date = { Date() }
    ) {
        self.pathProvider = pathProvider
        self.radioProvider = radioProvider
        self.scheduleRadioChange = scheduleRadioChange
        self.dateProvider = dateProvider
        queue.setSpecific(key: queueKey, value: true)
    }

    deinit {
        pathProvider.stop()
        radioProvider.stop()
    }


    // MARK: - Instrumentation

    /// Starts monitoring network connectivity changes.
    ///
    /// ## Important
    ///
    /// Call this method after setting up your `statusChangeHandler` if you want to receive
    /// network change callbacks.
    public func startDetection() {
        queue.async { [self] in
            startDetectionOnQueue()
        }
    }

    private func startDetectionOnQueue() {
        guard !isDetecting else {
            return
        }

        isDetecting = true
        detectionGeneration += 1
        isInitialEvent = true
        let generation = detectionGeneration

        pathProvider.start(on: queue) { [weak self] update in
            guard let self else {
                return
            }

            // Debounce by callback receipt time, even if the monitor queue is busy.
            let timestamp = dateProvider()
            let radioType = update.connectionType == .cellular ? radioProvider.currentRadioType : nil
            queue.async { [weak self] in
                self?.handlePathUpdate(update, timestamp: timestamp, radioType: radioType, generation: generation)
            }
        }
        radioProvider.start { [weak self] in
            guard let self else {
                return
            }

            scheduleRadioChange(queue) { [weak self] in
                self?.enqueueRadioChange(generation: generation)
            }
        }

        // Read the radio type after path callbacks already queued by start, preserving their ordering.
        queue.async { [weak self] in
            guard let self, isDetecting, detectionGeneration == generation else {
                return
            }

            networkChangeEvent.radioType =
                networkChangeEvent.connectionType == .cellular
                ? radioProvider.currentRadioType
                : nil
        }
    }

    /// Requests a stop and returns before the monitor processes it.
    ///
    /// Pending network status callbacks may run after this method returns.
    /// Use ``stopDetectionWithCompletion(_:)`` when you need to wait until
    /// callbacks from the stopped detection run have finished.
    public func stopDetection() {
        stopDetectionWithCompletion {}
    }

    /// Requests a stop and calls the completion after the current detection run ends.
    ///
    /// The completion runs after all pending status change callbacks have finished.
    /// Any objects captured as unowned by the status change handler should be
    /// kept alive until the completion runs.
    ///
    /// - Parameter completion: Called on the monitor queue after provider cancellation,
    ///   or when the stop request is processed if detection is already stopped.
    public func stopDetectionWithCompletion(_ completion: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            defer { completion() }

            guard isDetecting else {
                return
            }

            isDetecting = false
            detectionGeneration += 1
            pathProvider.stop()
            radioProvider.stop()
        }
    }

    private func performOnQueue(_ work: () -> Void) {
        if DispatchQueue.getSpecific(key: queueKey) == true {
            work()
        }
        else {
            queue.sync(execute: work)
        }
    }

    func waitForPendingEvents() {
        performOnQueue {}
    }

    private func handlePathUpdate(_ update: NetworkPathUpdate, timestamp: Date, radioType: String?, generation: Int) {
        guard isDetecting, detectionGeneration == generation else {
            return
        }

        networkChangeEvent.timestamp = timestamp
        networkChangeEvent.isConnected = update.isConnected
        networkChangeEvent.connectionType = update.connectionType
        networkChangeEvent.radioType = radioType

        if isInitialEvent {
            isInitialEvent = false
            previousChangeEvent = networkChangeEvent
        }
        else {
            sendNetworkChangeSpan()
        }
    }

    private func sendNetworkChangeSpan() {
        if networkChangeEvent.connectionType != .cellular {
            networkChangeEvent.radioType = nil
        }
        if networkChangeEvent.isDebouncedChange(from: previousChangeEvent) {
            destination.send(networkEvent: networkChangeEvent, sharedState: sharedState)

            statusChangeHandler?(
                networkChangeEvent.isConnected,
                networkChangeEvent.connectionType,
                networkChangeEvent.radioType
            )
            previousChangeEvent = networkChangeEvent
        }
    }

    private func enqueueRadioChange(generation: Int) {
        if DispatchQueue.getSpecific(key: queueKey) == true {
            // The production scheduler already runs here after stabilization.
            let timestamp = dateProvider()
            let radioType = radioProvider.currentRadioType
            queue.async { [weak self] in
                self?.handleRadioChange(timestamp: timestamp, radioType: radioType, generation: generation)
            }
        }
        else {
            // An injected scheduler may deliver from another queue.
            queue.async { [weak self] in
                guard let self else {
                    return
                }

                handleRadioChange(timestamp: dateProvider(), radioType: radioProvider.currentRadioType, generation: generation)
            }
        }
    }

    private func handleRadioChange(timestamp: Date, radioType: String?, generation: Int) {
        guard isDetecting, detectionGeneration == generation, !isInitialEvent else {
            return
        }

        networkChangeEvent.timestamp = timestamp
        networkChangeEvent.radioType = radioType
        sendNetworkChangeSpan()
    }
}
