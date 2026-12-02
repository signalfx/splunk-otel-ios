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

@testable import SplunkAppStart

extension AppStartReducerTests {

    func testPromptSceneActivationBeyondMaximumDurationIsSuppressedInsteadOfWarm() {
        let processStart = Date(timeIntervalSinceReferenceDate: 19_250)
        let foreground = processStart.addingTimeInterval(0.2)
        let active = processStart.addingTimeInterval(
            AppStartReducer.maximumAppStartDuration + 0.1
        )
        let evidence = AppStartReducer.Evidence(
            processStart: processStart,
            launchOrigin: .background,
            didFinishLaunching: nil,
            foregroundBoundary: nil,
            didBecomeActive: nil,
            sceneLifecycleEnabled: true,
            backgroundEntryNotificationIsReliable: true
        )
        let foregroundResult = AppStartReducer.reduce(
            state: .initial(evidence),
            event: .willEnterForeground(foreground)
        )
        let activationResult = AppStartReducer.reduce(
            state: foregroundResult.state,
            event: .didBecomeActive(active)
        )

        XCTAssertEqual(
            activationResult.state,
            .active(.suppressed(.maxDurationExceeded))
        )
        guard case .suppress(.maxDurationExceeded) = activationResult.action else {
            XCTFail("Expected an overlong cold scene activation to be suppressed by the duration guard.")
            return
        }
    }
}
