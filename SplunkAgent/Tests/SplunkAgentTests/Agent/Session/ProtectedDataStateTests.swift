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
import Testing

@testable import SplunkAgent

/// What an empty read of the stored sessions means, decided from the bundle and the shared application.
@Suite
struct ProtectedDataStateTests {

    // MARK: - Deciding the state

    /// Outside an app, as in an app extension or a test runner, there is no protected data to wait for.
    @Test
    func outsideAnAppBundleProtectedDataIsAvailableWithoutAskingTheApplication() {
        var didAskApplication = false

        let state = ProtectedDataState.current(isAppBundle: false) {
            didAskApplication = true

            return false
        }

        #expect(state == .available)
        #expect(!didAskApplication)
    }

    /// In an app, before `UIApplicationMain` creates the application object, as in a SwiftUI `App.init`.
    @Test
    func inAnAppBeforeTheApplicationExistsTheStateIsNotYetKnown() {
        #expect(ProtectedDataState.current(isAppBundle: true) { nil } == .notYetKnown)
    }

    /// In an app, the application's `isProtectedDataAvailable` decides the state.
    @Test(arguments: [(true, ProtectedDataState.available), (false, .unavailable)])
    func inAnAppTheApplicationDecidesTheState(isProtectedDataAvailable: Bool, expected: ProtectedDataState) {
        #expect(ProtectedDataState.current(isAppBundle: true) { isProtectedDataAvailable } == expected)
    }


    // MARK: - Reading the shared application

    #if os(iOS) || os(tvOS) || os(visionOS)

        /// The test runner is not an app, so it has no application object: the read gives `nil` instead of trapping.
        @Test
        @MainActor
        func readingTheSharedApplicationOutsideAnAppGivesNil() throws {
            try #require(Bundle.main.bundleURL.pathExtension != "app")

            #expect(ProtectedDataState.isSharedApplicationProtectedDataAvailable() == nil)
            #expect(ProtectedDataState.current() == .available)
        }

    #endif
}
