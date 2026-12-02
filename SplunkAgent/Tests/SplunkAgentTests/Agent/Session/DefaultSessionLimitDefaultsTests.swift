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

@testable import SplunkAgent

/// The default 15-minute background timeout and 4-hour maximum length.
extension DefaultSessionTests {

    // MARK: - Default values

    func testDefaultLimitValues() throws {
        XCTAssertEqual(ConfigurationDefaults.sessionTimeout, 900)
        XCTAssertEqual(ConfigurationDefaults.maxSessionLength, 14_400)

        let configuration = try ConfigurationTestBuilder.buildDefault()

        XCTAssertEqual(configuration.sessionTimeout, 900)
        XCTAssertEqual(configuration.maxSessionLength, 14_400)
    }


    // MARK: - Deadlines without overrides

    func testDefaultDeadlinesWithoutOverrides() throws {
        let center = NotificationCenter()
        let scheduler = ManualDeadlineScheduler()
        let fixture = makeFixture(activity: .active, notificationCenter: center, scheduler: scheduler)
        let agent = try makeOwner(of: fixture.session)
        let start = try XCTUnwrap(fixture.session.currentSessionStart)

        XCTAssertNil(fixture.session.testSessionTimeout)
        XCTAssertNil(fixture.session.testMaxSessionLength)
        XCTAssertEqual(scheduler.pendingDeadlines, [start.addingTimeInterval(14_400)])

        let backgroundDate = fixture.clock.now
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)

        XCTAssertEqual(scheduler.pendingDeadlines, [backgroundDate.addingTimeInterval(900)])
        XCTAssertTrue(fixture.session.owner === agent)
    }

    func testSessionWithoutOwnerUsesDefaultLimits() {
        let fixture = makeFixture(activity: .active)

        XCTAssertNil(fixture.session.owner)
        XCTAssertEqual(fixture.session.sessionTimeout, 900)
        XCTAssertEqual(fixture.session.maxSessionLength, 14_400)
    }


    // MARK: - Helpers

    /// Builds the agent that owns `session`, with a configuration handler that fetches no remote configuration.
    private func makeOwner(of session: DefaultSession) throws -> SplunkRum {
        let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: UUID().uuidString)
        let configuration = try ConfigurationTestBuilder.buildDefault()
        let agent = SplunkRum(
            configurationHandler: ConfigurationHandlerNonOperational(for: configuration),
            user: DefaultUser(),
            session: session,
            appStateManager: AppStateManager(appStateModel: AppStateModel(storage: storage)),
            sessionSampler: SamplerFactory.alwaysOnSampler()
        )
        session.owner = agent
        session.activate()

        return agent
    }
}
