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

    /// Runs the "session A, no session, session B" sequence end to end in a real web view.
    ///
    /// A real `DefaultSession` drives the agent's shared state and the `WebView` proxy. A local page
    /// with a stub of the Browser RUM getter reads the native session ID by push and by pull.
    @MainActor
    final class WebViewSessionGapTests: XCTestCase {

        // MARK: - Static constants

        private static let firstSessionId = "session-a"
        private static let secondSessionId = "session-b"
        private static let sessionTimeout: TimeInterval = 15 * 60


        // MARK: - Tests

        func testPageSeesSessionNoSessionAndNextSession() async throws {
            try await BrowserRumStubPage.warmUp()

            let clock = DefaultSessionTests.TestClock(now: Date())
            let activity = DefaultSessionTests.TestActivity(.active)
            let lifecycle = NotificationCenter()

            // The application is active at install, so session A starts at activation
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

            // Session A: the page reads it when it loads
            let loaded = try await page.nextMessage(.load) {
                webView.loadHTMLString(BrowserRumStubPage.html, baseURL: nil)
            }
            XCTAssertEqual(loaded.sessionId, Self.firstSessionId)
            XCTAssertTrue(loaded.hasMetadata)
            try await assertPull(returns: Self.firstSessionId, from: page, in: webView)

            // No session: the grace period expires in the background, and the return ends A without a replacement
            activity.value = .background
            lifecycle.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            clock.advance(by: Self.sessionTimeout + 1)
            activity.value = .inactive

            let ended = try await page.nextMessage(.change) {
                lifecycle.post(name: UIApplication.willEnterForegroundNotification, object: nil)
            }
            XCTAssertNil(session.currentSessionId)
            try await assertPage(page, in: webView, after: ended, holds: "", hasMetadata: false)

            // Session B: the application becomes active
            activity.value = .active

            let started = try await page.nextMessage(.change) {
                lifecycle.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            }
            XCTAssertEqual(session.currentSessionId, Self.secondSessionId)
            try await assertPage(page, in: webView, after: started, holds: Self.secondSessionId, hasMetadata: true)

            // The page never saw A again after the end, and never saw B before it started
            XCTAssertEqual(page.sessionIds(of: .change), ["", Self.secondSessionId])
            XCTAssertEqual(
                page.sessionIds(of: .pull),
                [Self.firstSessionId, Self.firstSessionId, "", "", Self.secondSessionId, Self.secondSessionId]
            )

            withExtendedLifetime(agent) {}
        }

        func testPageSeesRotatedSession() async throws {
            try await BrowserRumStubPage.warmUp()

            let lifecycle = NotificationCenter()

            let session = makeSession(clock: { Date() }, activity: { .active }, notificationCenter: lifecycle)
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

            // A rotation pushes the new session into the page, and later reads and pulls return it
            let rotated = try await page.nextMessage(.change) {
                session.rotateSession()
            }
            XCTAssertEqual(session.currentSessionId, Self.secondSessionId)
            try await assertPage(page, in: webView, after: rotated, holds: Self.secondSessionId, hasMetadata: true)

            XCTAssertEqual(page.sessionIds(of: .change), [Self.secondSessionId])

            withExtendedLifetime(agent) {}
        }


        // MARK: - Setup

        /// Builds a session that observes lifecycle notifications and posts its transitions on `notificationCenter`.
        ///
        /// A private center keeps live agent objects left by other tests from reacting to them.
        private func makeSession(
            clock: @escaping @Sendable () -> Date,
            activity: @escaping @Sendable () -> ApplicationActivity,
            notificationCenter: NotificationCenter
        ) -> DefaultSession {
            let sessionIds = TestIdGenerator(ids: [Self.firstSessionId, Self.secondSessionId], fallback: "unexpected-session")
            let storage = UserDefaultsStorageTestBuilder.buildCleanStorage(named: "WebViewSessionGapTests")

            let session = DefaultSession(
                sessionsModel: SessionsModel(storage: storage),
                clock: clock,
                idGenerator: { sessionIds.make() },
                notificationCenter: notificationCenter,
                applicationActivity: activity,
                scheduleDeadline: { _, _ in nil }
            )
            session.testSessionTimeout = Self.sessionTimeout

            return session
        }


        // MARK: - Page checks

        /// Checks a session change pushed into the page, then both ways the page asks native for it.
        private func assertPage(
            _ page: BrowserRumStubPage,
            in webView: WKWebView,
            after push: BrowserRumStubPage.Message,
            holds expectedId: String,
            hasMetadata expectedMetadata: Bool,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            XCTAssertEqual(push.sessionId, expectedId, "Pushed ID", file: file, line: line)
            XCTAssertEqual(push.hasMetadata, expectedMetadata, "Pushed metadata", file: file, line: line)

            let cached = try await page.nextMessage(.read) {
                webView.evaluateJavaScript("window.brumStub.read();")
            }
            XCTAssertEqual(cached.sessionId, expectedId, "Cached getter value", file: file, line: line)

            try await assertPull(returns: expectedId, from: page, in: webView, file: file, line: line)
        }

        /// Checks that both bridge getters receive the expected ID when they ask native.
        ///
        /// The synchronous getter asks native in the background once its 5 s window has passed on the
        /// page's clock. The asynchronous getter always asks native.
        private func assertPull(
            returns expectedId: String,
            from page: BrowserRumStubPage,
            in webView: WKWebView,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            let refreshed = try await page.nextMessage(.pull) {
                webView.evaluateJavaScript("window.brumStub.refresh();")
            }
            XCTAssertEqual(refreshed.sessionId, expectedId, "Synchronous getter refresh", file: file, line: line)

            let asynchronous = try await page.nextMessage(.asynchronousRead) {
                webView.evaluateJavaScript("window.brumStub.readAsynchronously();")
            }
            XCTAssertEqual(asynchronous.sessionId, expectedId, "Asynchronous getter", file: file, line: line)
        }
    }
#endif
