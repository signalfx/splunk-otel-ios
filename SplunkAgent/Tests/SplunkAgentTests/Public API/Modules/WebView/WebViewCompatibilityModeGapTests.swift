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

#if canImport(WebKit)
    import Foundation
    import WebKit
    import XCTest

    @testable import SplunkAgent
    @testable import SplunkCommon
    @testable import SplunkWebView

    /// Runs the background-timeout rotation of a session end to end in a real web view.
    ///
    /// In compatibility mode (`allowBackgroundSessionCreation` is `true`), the return after the background
    /// timeout rotates the session, so the page gets the next session's ID at once.
    @MainActor
    final class WebViewCompatibilityModeGapTests: XCTestCase {

        // MARK: - Static constants

        private static let firstSessionId = "session-a"
        private static let secondSessionId = "session-b"
        private static let sessionTimeout: TimeInterval = 15 * 60


        // MARK: - Tests

        func testPageSeesRotationAfterBackgroundTimeout() async throws {
            try await BrowserRumStubPage.warmUp()

            let clock = DefaultSessionTests.TestClock(now: Date())
            let activity = DefaultSessionTests.TestActivity(.active)
            let lifecycle = NotificationCenter()

            // Session A starts at activation
            let session = makeSession(clock: { clock.now }, activity: { activity.value }, notificationCenter: lifecycle)
            let agent = try AgentTestBuilder.build(with: ConfigurationTestBuilder.buildDefault(), session: session)
            agent.webViewProxy = WebView(module: WebViewInstrumentation(), sharedState: agent.sharedState, notificationCenter: lifecycle)
            XCTAssertEqual(session.currentSessionId, Self.firstSessionId)

            let webView = WKWebView()
            let page = BrowserRumStubPage()
            page.attach(to: webView)

            defer {
                page.detach(from: webView)
            }

            agent.webViewNativeBridge.integrateWithBrowserRum(webView)

            let loaded = try await page.nextMessage(.load) {
                webView.loadHTMLString(BrowserRumStubPage.html, baseURL: nil)
            }
            XCTAssertEqual(loaded.sessionId, Self.firstSessionId)

            // The grace period passes in the background; the return rotates A into B
            activity.value = .background
            lifecycle.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            clock.advance(by: Self.sessionTimeout + 1)
            activity.value = .inactive

            let rotated = try await page.nextMessage(.change) {
                lifecycle.post(name: UIApplication.willEnterForegroundNotification, object: nil)
            }
            XCTAssertEqual(session.currentSessionId, Self.secondSessionId)
            XCTAssertEqual(rotated.sessionId, Self.secondSessionId, "Pushed ID")
            XCTAssertTrue(rotated.hasMetadata, "Pushed metadata")

            let cached = try await page.nextMessage(.read) {
                webView.evaluateJavaScript("window.brumStub.read();")
            }
            XCTAssertEqual(cached.sessionId, Self.secondSessionId, "Cached getter value")

            // The page saw one change, to B, and never an empty ID
            XCTAssertEqual(page.sessionIds(of: .change), [Self.secondSessionId])

            withExtendedLifetime(agent) {}
        }


        // MARK: - Setup

        /// Builds a session in compatibility mode that observes lifecycle notifications and posts its
        /// transitions on `notificationCenter`.
        ///
        /// A private center keeps live agent objects left by other tests from reacting to them.
        private func makeSession(
            clock: @escaping @Sendable () -> Date,
            activity: @escaping @Sendable () -> ApplicationActivity,
            notificationCenter: NotificationCenter
        ) -> DefaultSession {
            let sessionIds = TestIdGenerator(ids: [Self.firstSessionId, Self.secondSessionId], fallback: "unexpected-session")
            let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: "WebViewCompatibilityModeGapTests")

            let session = DefaultSession(
                sessionsModel: SessionsModel(storage: storage),
                allowBackgroundSessionCreation: true,
                clock: clock,
                idGenerator: { sessionIds.make() },
                notificationCenter: notificationCenter,
                applicationActivity: activity,
                scheduleDeadline: { _, _ in nil }
            )
            session.testSessionTimeout = Self.sessionTimeout

            return session
        }
    }
#endif
