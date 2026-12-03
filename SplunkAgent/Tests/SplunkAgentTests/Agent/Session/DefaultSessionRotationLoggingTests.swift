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
    func testBackgroundTimeoutRotationIsLogged() throws {
        let destination = RecordingLogDestination()
        let processor = DefaultLogProcessor(
            poolName: PackageIdentifier.instance(),
            subsystem: PackageIdentifier.default,
            destinations: [destination]
        )
        .verbosity(.verbose)
        defer { processor.verbosity(.silent) }

        let session = try DefaultSessionTestBuilder.build(named: "backgroundTimeoutLogTest")
        session.testSessionTimeout = 0
        session.enterBackground = Date().addingTimeInterval(-1)
        session.refreshSession()
        session.testSessionTimeout = nil

        XCTAssertTrue(
            destination.waitForMessage(containing: "exceeded the length limit for running in background"),
            "The background timeout rotation was not logged."
        )
    }
}
