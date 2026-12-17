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

import CiscoLogger
import SplunkCommon
import XCTest

@testable import SplunkAgent

/// The log messages of session rotations.
extension DefaultSessionTests {

    // MARK: - Rotation logging

    /// The refresh logs a background timeout rotation, with its own message.
    ///
    /// The session logs to a pool of its own, which only this test's processor reads. The agent's pool is
    /// shared by every test in the process, and its settings are shared too: any test that stops an agent
    /// silences it. The test creates the processor with the async initializer, which returns once the
    /// processor is registered, because a record reaches only the processors registered when it is delivered.
    /// The settings of the new pool reach the session's logger asynchronously, so the test waits until the
    /// logger reaches the processor before it makes the session rotate.
    func testBackgroundTimeoutRotationIsLogged() async throws {
        let poolName = PackageIdentifier.instance(named: "rotationLogTest-\(UUID().uuidString)")
        let destination = RecordingLogDestination()
        let processor = await DefaultLogProcessor(
            poolName: poolName,
            subsystem: PackageIdentifier.default,
            destinations: [destination]
        )
        .verbosity(.verbose)

        let session = try DefaultSessionTestBuilder.build(named: "backgroundTimeoutLogTest", logPoolName: poolName)
        let isReady = await destination.waitUntilReceiving(from: session.logger)
        XCTAssertTrue(isReady, "The session's logger did not reach the test's log processor.")

        session.testSessionTimeout = 0
        session.enterBackground = Date().addingTimeInterval(-1)
        session.refreshSession()
        session.testSessionTimeout = nil

        let isLogged = await destination.waitForMessage(containing: "exceeded the length limit for running in background")
        XCTAssertTrue(isLogged, "The background timeout rotation was not logged.")

        // Keeps the processor registered until the message has arrived
        withExtendedLifetime(processor) {}
    }
}
