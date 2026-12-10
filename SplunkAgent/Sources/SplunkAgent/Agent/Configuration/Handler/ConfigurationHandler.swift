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

internal import CiscoLogger
import Combine
import Foundation
internal import SplunkCommon

final class ConfigurationHandler: AgentConfigurationHandler, ObservableObject {

    // MARK: - Internal properties

    var configuration: any AgentConfigurationProtocol {
        configurationLock.withLock { storedConfiguration }
    }

    let apiClient: AgentAPIClient
    let storage: KeyValueStorage

    var reloadSessionTimer: Timer?
    var cancellables: [AnyCancellable] = []

    let logger = DefaultLogAgent(poolName: PackageIdentifier.instance(), category: "Agent")


    // MARK: - Public properties

    var configurationData: Data? {
        configurationLock.withLock { storedConfigurationData }
    }


    // MARK: - Private properties

    private let configurationLock = NSLock()
    private let storageQueue = DispatchQueue(label: "com.splunk.rum.remote-configuration-storage")
    private var storedConfiguration: any AgentConfigurationProtocol
    private var storedConfigurationData: Data?


    // MARK: - Initialization

    init(for configuration: any AgentConfigurationProtocol, apiClient: AgentAPIClient, storage: KeyValueStorage = UserDefaultsStorage()) {
        storedConfiguration = configuration
        self.apiClient = apiClient
        self.storage = storage

        applyConfiguration(data: loadStoredConfiguration())
        setupObservers()
        loadRemoteConfiguration()
    }


    // MARK: - Deinitialization

    deinit {
        invalidateReloadSessionTimer()
    }


    // MARK: - Private functions

    private func setupObservers() {
        NotificationCenter
            .default
            .publisher(for: DefaultSession.sessionWillResetNotification)
            .sink { [weak self] _ in
                self?.logger
                    .log(level: .info) {
                        "Session will reset, fetching new configuration."
                    }

                self?.loadRemoteConfiguration()
            }
            .store(in: &cancellables)
    }


    // MARK: - Applying configuration

    /// Applies a configuration payload and announces a change to the effective session limits.
    ///
    /// Concurrent fetches compare and merge against the latest committed limits. Observers can read
    /// the configuration in response to a notification.
    func applyConfiguration(data: Data?, persist: Bool = false) {
        let remoteConfiguration: RemoteConfiguration?
        do {
            remoteConfiguration = try data.flatMap { $0.isEmpty ? nil : try RemoteConfiguration.decode($0) }
        }
        catch {
            remoteConfiguration = nil
            logger.log(level: .info) {
                "Failed to decode remote configuration data with an error: \(error)."
            }
        }

        let limitsChanged = configurationLock.withLock {
            storedConfigurationData = data
            let previousLimits = (storedConfiguration.sessionTimeout, storedConfiguration.maxSessionLength)
            storedConfiguration.mergeRemote(remoteConfiguration)

            // Enqueue in commit order. Storage can invoke UserDefaults observers.
            if persist, let data {
                storageQueue.async { self.storeConfiguration(data) }
            }

            return (storedConfiguration.sessionTimeout, storedConfiguration.maxSessionLength) != previousLimits
        }

        if limitsChanged {
            NotificationCenter.default.post(name: Self.sessionLimitsDidChangeNotification, object: self)
        }
    }
}


extension ConfigurationHandler {

    // MARK: - Notifications

    /// Posted after a remote configuration changes the session timeout or the maximum session length.
    ///
    /// It can be posted on any thread. The `object` of the notification is the handler. There is no
    /// `userInfo` dictionary.
    static let sessionLimitsDidChangeNotification = Notification.Name(
        PackageIdentifier.default(named: "session-limits-did-change")
    )
}
