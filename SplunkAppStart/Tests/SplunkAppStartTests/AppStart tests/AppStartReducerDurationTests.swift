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

    // MARK: - Maximum duration

    func testMaximumDurationIsTenSeconds() {
        XCTAssertEqual(AppStartReducer.maximumAppStartDuration, 10)
    }

    func testDurationAtAndAroundMaximum() {
        checkDurationBoundaries([
            (duration: 9.999, suppression: nil),
            (duration: 10, suppression: nil),
            (duration: 10.001, suppression: .maxDurationExceeded)
        ])
    }

    func testDurationAtAndAroundZero() {
        checkDurationBoundaries([
            (duration: -0.001, suppression: .invalidTimestampOrder),
            (duration: 0, suppression: nil),
            (duration: 0.001, suppression: nil)
        ])
    }

    func testLongBackgroundResidenceIsExcludedFromWarmDuration() {
        let processStart = Date(timeIntervalSinceReferenceDate: 20_000)
        let foreground = processStart.addingTimeInterval(13 * 60 * 60)
        let active = foreground.addingTimeInterval(0.25)
        var state = durationInitialState(
            processStart: processStart,
            launchOrigin: .background
        )

        state =
            AppStartReducer.reduce(
                state: state,
                event: .willEnterForeground(foreground)
            )
            .state
        let result = AppStartReducer.reduce(
            state: state,
            event: .didBecomeActive(active)
        )

        guard case let .send(span) = result.action else {
            XCTFail("Expected a boundary-bounded warm AppStart.")
            return
        }

        XCTAssertEqual(span.type, .warm)
        XCTAssertEqual(span.start, foreground)
        XCTAssertEqual(span.end, active)
        XCTAssertEqual(
            span.end.timeIntervalSince(span.start),
            0.25,
            accuracy: 0.000001
        )
    }

    func testHotStartCannotExceedMaximumDuration() {
        let foreground = Date(timeIntervalSinceReferenceDate: 22_000)
        let foregrounding = AppStartReducer.reduce(
            state: .background(.emitted),
            event: .willEnterForeground(foreground)
        )
        let result = AppStartReducer.reduce(
            state: foregrounding.state,
            event: .didBecomeActive(
                foreground.addingTimeInterval(13 * 60 * 60)
            )
        )

        // Suppression applies only to this activation. The already-emitted
        // initial resolution remains intact so later hot starts can be measured.
        XCTAssertEqual(result.state, .active(.emitted))
        guard case .suppress(.maxDurationExceeded) = result.action else {
            XCTFail("Expected an overlong hot AppStart to be suppressed.")
            return
        }
    }

    func testValidHotStartAfterOverlongHotStartIsStillEmitted() {
        let firstForeground = Date(timeIntervalSinceReferenceDate: 23_000)
        var state =
            AppStartReducer.reduce(
                state: .background(.emitted),
                event: .willEnterForeground(firstForeground)
            )
            .state
        state =
            AppStartReducer.reduce(
                state: state,
                event: .didBecomeActive(
                    firstForeground.addingTimeInterval(13 * 60 * 60)
                )
            )
            .state
        state =
            AppStartReducer.reduce(
                state: state,
                event: .didEnterBackground
            )
            .state

        let secondForeground = firstForeground.addingTimeInterval(14 * 60 * 60)
        state =
            AppStartReducer.reduce(
                state: state,
                event: .willEnterForeground(secondForeground)
            )
            .state
        let result = AppStartReducer.reduce(
            state: state,
            event: .didBecomeActive(secondForeground.addingTimeInterval(0.2))
        )

        guard case let .send(span) = result.action else {
            XCTFail("Expected the next valid hot AppStart to be emitted.")
            return
        }

        XCTAssertEqual(span.type, .hot)
        XCTAssertEqual(span.start, secondForeground)
        XCTAssertEqual(
            span.end.timeIntervalSince(span.start),
            0.2,
            accuracy: 0.000001
        )
    }

    // MARK: - Boundary scenarios

    /// Exercises the actual classification paths using synthetic event timestamps.
    private func checkDurationBoundaries(_ boundaries: [(duration: TimeInterval, suppression: AppStartSuppressionReason?)]) {
        let processStart = Date(timeIntervalSinceReferenceDate: 19_000)
        let foreground = processStart.addingTimeInterval(13 * 60 * 60)
        let origins: [AppStartReducer.LaunchOrigin] = [.background, .foregroundResumed, .prewarmed]
        let warmScenarios = origins.map { origin in
            let state = durationInitialState(processStart: processStart, launchOrigin: origin)
            return DurationScenario(
                label: String(describing: origin),
                state: AppStartReducer.reduce(state: state, event: .willEnterForeground(foreground)).state,
                type: .warm,
                start: foreground
            )
        }
        let coldAndHotScenarios = [
            DurationScenario(
                label: "foreground launch",
                state: durationInitialState(processStart: processStart, launchOrigin: .foreground),
                type: .cold,
                start: processStart
            ),
            DurationScenario(
                label: "subsequent foreground",
                state: AppStartReducer.reduce(state: .background(.emitted), event: .willEnterForeground(foreground)).state,
                type: .hot,
                start: foreground
            )
        ]

        for scenario in coldAndHotScenarios + warmScenarios {
            for boundary in boundaries {
                checkDuration(scenario, duration: boundary.duration, suppression: boundary.suppression)
            }
        }
    }

    private func checkDuration(
        _ scenario: DurationScenario,
        duration: TimeInterval,
        suppression: AppStartSuppressionReason?
    ) {
        let end = scenario.start.addingTimeInterval(duration)
        let label = "\(scenario.label), duration \(duration)"
        let result = AppStartReducer.reduce(state: scenario.state, event: .didBecomeActive(end))

        if let suppression {
            guard case let .suppress(reason) = result.action else {
                XCTFail("Expected suppression for \(label)")
                return
            }

            XCTAssertEqual(reason, suppression, label)
            let expectedResolution: AppStartReducer.Resolution = scenario.type == .hot ? .emitted : .suppressed(suppression)
            XCTAssertEqual(result.state, .active(expectedResolution), label)
            return
        }

        guard case let .send(span) = result.action else {
            XCTFail("Expected AppStart for \(label)")
            return
        }

        XCTAssertEqual(result.state, .active(.emitted), label)
        XCTAssertEqual(span.type, scenario.type, label)
        XCTAssertEqual(span.start, scenario.start, label)
        XCTAssertEqual(span.end, end, label)
        XCTAssertEqual(span.end.timeIntervalSince(span.start), duration, accuracy: 0.000001, label)
    }
}

private struct DurationScenario {
    let label: String
    let state: AppStartReducer.State
    let type: AppStartType
    let start: Date
}

private func durationInitialState(
    processStart: Date,
    launchOrigin: AppStartReducer.LaunchOrigin
) -> AppStartReducer.State {
    .initial(
        AppStartReducer.Evidence(
            processStart: processStart,
            launchOrigin: launchOrigin,
            didFinishLaunching: nil,
            foregroundBoundary: nil,
            didBecomeActive: nil
        )
    )
}
