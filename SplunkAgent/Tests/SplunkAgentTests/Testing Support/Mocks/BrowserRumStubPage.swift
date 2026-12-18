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

    /// A local page with a stub of the Browser RUM getter, and a recorder of the messages it posts.
    ///
    /// The page reports every value the test checks through its message handler, so each step waits
    /// on a WebKit callback with a timeout. Its clock moves only when the test refreshes it, so the
    /// bridge asks native only when the test lets it.
    @MainActor
    final class BrowserRumStubPage: NSObject {

        // MARK: - Inline types

        enum Kind: String {
            case load
            case read
            case asynchronousRead
            case change
            case pull
        }

        struct Message {
            let kind: Kind
            let sessionId: String
            let hasMetadata: Bool
        }

        enum WaitError: Error {
            case timedOut(String)
        }


        // MARK: - Static constants

        static let handlerName = "brumStub"

        /// How long each step waits for the page's message.
        ///
        /// Under Thread Sanitizer, the first page load of a test process can take about a minute on a
        /// busy machine, so the wait is longer there.
        nonisolated static let timeout: TimeInterval = isThreadSanitizerLoaded ? 120 : 30

        /// Whether the Thread Sanitizer runtime is loaded into the test process.
        ///
        /// `RTLD_DEFAULT` (-2) makes `dlsym` search every loaded image.
        private nonisolated static let isThreadSanitizerLoaded = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "__tsan_init") != nil

        static let html = """
            <!DOCTYPE html>
            <html>
            <head>
            <script>
            (function () {
                const bridge = window.SplunkRumNative;
                const report = function (kind, sessionId) {
                    window.webkit.messageHandlers.brumStub.postMessage({
                        kind: kind,
                        sessionId: typeof sessionId === "string" ? sessionId : "not a string: " + String(sessionId),
                        hasMetadata: Boolean(bridge && bridge.nativeSessionMetadata !== null)
                    });
                };

                if (!bridge) {
                    report("load", undefined);
                    return;
                }

                const pageStart = Date.now();
                let elapsed = 0;
                Date.now = function () { return pageStart + elapsed; };

                const fetchSessionId = bridge._fetchSessionId;
                bridge._fetchSessionId = function () {
                    return fetchSessionId().then(function (reply) {
                        report("pull", reply.sessionId);
                        return reply;
                    });
                };

                bridge.onNativeSessionIdChanged = function (change) {
                    report("change", change.currentId);
                };

                window.brumStub = {
                    read: function () {
                        report("read", bridge.getNativeSessionId());
                    },
                    refresh: function () {
                        elapsed += 5001;
                        bridge.getNativeSessionId();
                    },
                    readAsynchronously: function () {
                        bridge.getNativeSessionIdAsync().then(function (sessionId) {
                            report("asynchronousRead", sessionId);
                        });
                    }
                };

                window.addEventListener("load", function () {
                    report("load", bridge.getNativeSessionId());
                });
            })();
            </script>
            </head>
            <body>Browser RUM stub</body>
            </html>
            """


        // MARK: - Private

        private var messages: [Message] = []
        private var waiters: [(kind: Kind, expectation: XCTestExpectation)] = []


        // MARK: - Web view

        func attach(to webView: WKWebView) {
            webView.configuration.userContentController.add(self, name: Self.handlerName)
        }

        func detach(from webView: WKWebView) {
            webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.handlerName)
        }


        // MARK: - Warm-up

        /// How many page loads in a row must each finish within ``readyLoadTime`` before the tests start.
        private static let readyLoads = 3

        /// The longest page load that counts as normal; most take well under a second.
        private static let readyLoadTime: TimeInterval = isThreadSanitizerLoaded ? 20 : 5

        /// Whether this process has seen WebKit load pages normally.
        ///
        /// Read and written on the main actor only.
        private static var isWebKitReady = false

        /// Waits, once per test process, until WebKit loads the stub page normally.
        ///
        /// In a test process, WebKit's helper processes sometimes stop answering for up to a few minutes
        /// (the log shows `WebProcessProxy::didBecomeUnresponsive`, at times also for the network process),
        /// mostly in the first minutes of the process, even before any agent exists. A page load started in
        /// that time outlasts the wait of a test step, whichever test runs first. So this method loads the
        /// page in new throwaway web views until ``readyLoads`` loads in a row each finished within
        /// ``readyLoadTime``, and the tests start after that.
        ///
        /// - Throws: `WaitError.timedOut` if WebKit does not load pages normally within ten step waits.
        static func warmUp() async throws {
            guard !isWebKitReady else {
                return
            }

            let deadline = Date().addingTimeInterval(timeout * 10)
            var normalLoadsInARow = 0

            while normalLoadsInARow < readyLoads {
                guard Date() < deadline else {
                    throw WaitError.timedOut("WebKit loads the stub page normally")
                }

                let start = Date()
                let loaded = await loadInThrowawayWebView()
                let isNormal = loaded && Date().timeIntervalSince(start) <= readyLoadTime
                normalLoadsInARow = isNormal ? normalLoadsInARow + 1 : 0
            }

            isWebKitReady = true
        }

        /// Loads the stub page in a new web view, and returns whether it loaded within the step waits.
        private static func loadInThrowawayWebView() async -> Bool {
            let webView = WKWebView()
            let page = BrowserRumStubPage()
            page.attach(to: webView)
            defer { page.detach(from: webView) }

            do {
                _ = try await page.nextMessage(.load) {
                    webView.loadHTMLString(html, baseURL: nil)
                }

                return true
            }
            catch {
                return false
            }
        }


        // MARK: - Messages

        /// Runs an action, then waits for the next message of the given kind.
        ///
        /// WebKit on the simulator occasionally drops a page load, so a load that posts nothing in time is
        /// started once more; the tests are about what the page sees after it loads.
        ///
        /// - Throws: `WaitError.timedOut` if the message does not arrive in time, which ends the test.
        func nextMessage(_ kind: Kind, timeout: TimeInterval = BrowserRumStubPage.timeout, after action: () -> Void) async throws -> Message {
            let attempts = kind == .load ? 2 : 1
            var description = ""

            for _ in 0 ..< attempts {
                let expectation = XCTestExpectation(description: "Browser RUM stub posts \(kind.rawValue)")
                let firstIndex = messages.count
                waiters.append((kind, expectation))

                action()

                let result = await XCTWaiter().fulfillment(of: [expectation], timeout: timeout)

                if result == .completed, let message = messages[firstIndex...].first(where: { $0.kind == kind }) {
                    return message
                }

                waiters.removeAll { $0.expectation === expectation }
                description = expectation.expectationDescription
            }

            throw WaitError.timedOut(description)
        }

        /// Returns the session IDs in the received messages of the given kind, in order.
        func sessionIds(of kind: Kind) -> [String] {
            messages
                .filter { $0.kind == kind }
                .map(\.sessionId)
        }
    }

    extension BrowserRumStubPage: WKScriptMessageHandler {

        // MARK: - WKScriptMessageHandler methods

        func userContentController(_: WKUserContentController, didReceive message: WKScriptMessage) {
            guard
                let body = message.body as? [String: Any],
                let kind = (body["kind"] as? String).flatMap(Kind.init(rawValue:)),
                let sessionId = body["sessionId"] as? String,
                let hasMetadata = body["hasMetadata"] as? Bool
            else {
                XCTFail("Unexpected message from the Browser RUM stub: \(message.body)")
                return
            }

            messages.append(Message(kind: kind, sessionId: sessionId, hasMetadata: hasMetadata))

            if let index = waiters.firstIndex(where: { $0.kind == kind }) {
                waiters.remove(at: index).expectation.fulfill()
            }
        }
    }
#endif
