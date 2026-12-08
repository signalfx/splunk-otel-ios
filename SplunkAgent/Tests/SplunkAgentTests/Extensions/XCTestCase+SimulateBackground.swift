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

import XCTest

@testable import SplunkAgent

#if os(iOS) || os(tvOS) || os(visionOS)

    extension XCTestCase {

        // MARK: - Simulated background

        func simulateBackgroundStay(duration: UInt32) async throws {
            // Watch for notification emitted from simulated UIKit
            _ = expectation(
                forNotification: UIApplication.didEnterBackgroundNotification,
                object: nil,
                handler: nil
            )

            // Send simulated enter into background
            NotificationCenter.default.post(
                name: UIApplication.didEnterBackgroundNotification,
                object: nil
            )

            sleep(duration)

            // We need to wait for notification delivery
            await MainActor.run {
                waitForExpectations(timeout: TimeInterval(duration), handler: nil)
            }

            // Send simulated leave from background
            NotificationCenter.default.post(
                name: UIApplication.willEnterForegroundNotification,
                object: nil
            )
        }
    }

#endif
