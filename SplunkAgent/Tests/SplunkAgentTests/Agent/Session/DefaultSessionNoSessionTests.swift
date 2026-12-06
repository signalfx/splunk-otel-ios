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
import XCTest

@testable import SplunkAgent

extension DefaultSessionTests {

    // MARK: - No current session

    /// With no session, a rotation, an end and a close change nothing and leave no record.
    func testRotateEndAndCloseWithoutSessionChangeNothing() {
        let center = NotificationCenter()
        let fixture = makeFixture(activity: .active, notificationCenter: center)
        let resets = observeResets(of: fixture.session, in: center)
        defer { resets.stop() }

        fixture.session.rotateSession()
        fixture.session.endSession()
        fixture.session.synchronized {
            fixture.session.closeCurrentSessionLocked(at: fixture.clock.now)
        }

        XCTAssertNil(fixture.session.currentSessionId)
        XCTAssertTrue(fixture.model.sessions.isEmpty)
        XCTAssertTrue(resets.events.isEmpty)
    }

    /// With no session, the maximum length is not exceeded and the background time is not too long.
    func testNoSessionIsNeitherTooLongNorInBackgroundTooLong() {
        let fixture = makeFixture(activity: .active)
        let later = fixture.clock.now.addingTimeInterval(1_000_000)

        let isTooLong = fixture.session.synchronized { fixture.session.isSessionTooLongLocked(at: later) }
        let isInBackgroundTooLong = fixture.session.synchronized { fixture.session.isInBackgroundTooLongLocked(at: later) }

        XCTAssertFalse(isTooLong)
        XCTAssertFalse(isInBackgroundTooLong)
    }

    /// In foreground-aware mode, a session never starts in the background, so the check does not
    /// start a timeout, even when the app reports the background.
    func testForegroundAwareModeStartsNoBackgroundTimeout() {
        let fixture = makeFixture(activity: .background, allowBackgroundSessionCreation: false)

        fixture.session.startTimeoutIfActivatedInBackground()

        XCTAssertNil(fixture.session.enterBackground)
        XCTAssertNil(fixture.session.currentSessionId)
    }
}
