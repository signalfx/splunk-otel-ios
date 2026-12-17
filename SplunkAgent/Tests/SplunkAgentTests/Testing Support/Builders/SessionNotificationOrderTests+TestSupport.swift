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

extension SessionNotificationOrderTests {

    // MARK: - Off-main activation

    private enum ActivationTestError: Error {
        case workerDidNotReturn
    }

    func startRefreshingOffMain(_ session: DefaultSession) throws {
        session.activate(waitsForInstall: true)
        let queued = DispatchSemaphore(value: 0)
        DispatchQueue.global()
            .async {
                session.startRefreshing()
                queued.signal()
            }
        guard queued.wait(timeout: .now() + 5) == .success else {
            throw ActivationTestError.workerDidNotReturn
        }

        XCTAssertNil(session.currentSessionId)
    }
}
