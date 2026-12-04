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
            event: .willEnterForegroundWithApplicationState(foreground, .inactive)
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

    func testSceneSilentPushThenOpenRemainsWarmWhenForegroundStateIsBackground() {
        let foregroundDelays: [TimeInterval] = [4.399, 4 * 60 * 60]
        for (index, foregroundDelay) in foregroundDelays.enumerated() {
            let processStart = Date(
                timeIntervalSinceReferenceDate: 19_500 + Double(index) * 20_000
            )
            let launch = processStart.addingTimeInterval(0.1)
            let foreground = processStart.addingTimeInterval(foregroundDelay)
            let active = foreground.addingTimeInterval(0.441)
            var state = AppStartReducer.State.initial(
                AppStartReducer.Evidence(
                    processStart: processStart,
                    launchOrigin: .unknown,
                    didFinishLaunching: nil,
                    foregroundBoundary: nil,
                    didBecomeActive: nil,
                    sceneLifecycleEnabled: true,
                    backgroundEntryNotificationIsReliable: true
                )
            )

            for event in [
                AppStartReducer.Event.didFinishLaunching(launch, .background),
                .willEnterForegroundWithApplicationState(foreground, .background)
            ] {
                state = AppStartReducer.reduce(state: state, event: event).state
            }

            let result = AppStartReducer.reduce(
                state: state,
                event: .didBecomeActive(active)
            )

            guard case let .send(span) = result.action else {
                XCTFail("Expected a push-launched app opened by the user to emit a warm AppStart.")
                continue
            }

            XCTAssertEqual(span.type, AppStartType.warm)
            XCTAssertEqual(span.start, foreground)
            XCTAssertEqual(span.end, active)
            XCTAssertEqual(span.end.timeIntervalSince(span.start), 0.441, accuracy: 0.000001)
        }
    }
}
