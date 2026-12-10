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
import Network

#if canImport(CoreTelephony)
    import CoreTelephony
#endif

struct NetworkPathUpdate {
    let isConnected: Bool
    let connectionType: ConnectionType
}

protocol NetworkMonitorPathProviding: AnyObject {
    func start(on queue: DispatchQueue, updateHandler: @escaping (NetworkPathUpdate) -> Void)
    func stop()
}

protocol NetworkMonitorRadioProviding: AnyObject {
    var currentRadioType: String? { get }

    func start(onChange: @escaping () -> Void)
    func stop()
}

final class NWPathMonitorProvider: NetworkMonitorPathProviding {
    private var monitor: NWPathMonitor?

    func start(on queue: DispatchQueue, updateHandler: @escaping (NetworkPathUpdate) -> Void) {
        stop()

        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            updateHandler(
                NetworkPathUpdate(
                    isConnected: path.status == .satisfied,
                    connectionType: Self.connectionType(for: path)
                )
            )
        }
        self.monitor = monitor
        monitor.start(queue: queue)
    }

    func stop() {
        monitor?.pathUpdateHandler = nil
        monitor?.cancel()
        monitor = nil
    }

    private static func connectionType(for path: NWPath) -> ConnectionType {
        if path.usesInterfaceType(.wifi) {
            return .wifi
        }

        if path.usesInterfaceType(.cellular) {
            return .cellular
        }

        if path.usesInterfaceType(.wiredEthernet) {
            return .wiredEthernet
        }

        if path.status == .unsatisfied {
            return .unavailable
        }

        let isVPN = path.availableInterfaces.contains { interface in
            interface.type == .other
                && (interface.name.lowercased().contains("utun")
                    || interface.name.lowercased().contains("ppp")
                    || interface.name.lowercased().contains("ipsec"))
        }

        return isVPN ? .vpn : .other
    }
}

final class SystemNetworkMonitorRadioProvider: NetworkMonitorRadioProviding {
    #if canImport(CoreTelephony)
        private let telephonyInfo = CTTelephonyNetworkInfo()
        private var observer: NSObjectProtocol?
    #endif

    var currentRadioType: String? {
        #if canImport(CoreTelephony)
            guard let technology = telephonyInfo.serviceCurrentRadioAccessTechnology?.values.first else {
                return nil
            }

            if #available(iOS 14.1, *) {
                if technology == CTRadioAccessTechnologyNRNSA {
                    return "NRNSA (5G Non-Standalone)"
                }
                if technology == CTRadioAccessTechnologyNR {
                    return "NR (5G Standalone)"
                }
            }

            switch technology {
            case CTRadioAccessTechnologyGPRS:
                return "GPRS (2G)"

            case CTRadioAccessTechnologyEdge:
                return "EDGE (2G)"

            case CTRadioAccessTechnologyWCDMA:
                return "WCDMA (3G)"

            case CTRadioAccessTechnologyHSDPA:
                return "HSDPA (3G)"

            case CTRadioAccessTechnologyHSUPA:
                return "HSUPA (3G)"

            case CTRadioAccessTechnologyCDMA1x:
                return "CDMA1x (2G)"

            case CTRadioAccessTechnologyCDMAEVDORev0:
                return "CDMA EV-DO Rev. 0 (3G)"

            case CTRadioAccessTechnologyCDMAEVDORevA:
                return "CDMA EV-DO Rev. A (3G)"

            case CTRadioAccessTechnologyCDMAEVDORevB:
                return "CDMA EV-DO Rev. B (3G)"

            case CTRadioAccessTechnologyeHRPD:
                return "eHRPD (3G)"

            case CTRadioAccessTechnologyLTE:
                return "LTE (4G)"

            default:
                return nil
            }
        #else
            return nil
        #endif
    }

    func start(onChange: @escaping () -> Void) {
        #if canImport(CoreTelephony)
            stop()
            observer = NotificationCenter.default.addObserver(
                forName: .CTServiceRadioAccessTechnologyDidChange,
                object: nil,
                queue: nil
            ) { _ in
                onChange()
            }
        #endif
    }

    func stop() {
        #if canImport(CoreTelephony)
            if let observer {
                NotificationCenter.default.removeObserver(observer)
                self.observer = nil
            }
        #endif
    }
}
