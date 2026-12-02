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

/// Holds each response until the test releases it, so a request can stay in flight while agent state changes.
///
/// Every request to ``host`` gets an empty `200` response, delivered only when the test calls
/// ``releaseResponse(for:)``. Client callbacks are delivered on the thread that started loading, in its run
/// loop modes, as Apple's CustomHTTPProtocol sample does.
final class HeldResponseURLProtocol: URLProtocol {

    // MARK: - Static constants

    static let host = "held-response.splunk.test"


    // MARK: - Private

    // Safety: the registry is guarded by `lock`. URLSession starts loading on its own thread while the
    // test registers expectations and releases responses on the main thread.
    private static let lock = NSLock()
    private static var loadingStarted: [String: XCTestExpectation] = [:]
    private static var heldRequests: [String: HeldResponseURLProtocol] = [:]

    // Written in `startLoading()` before the instance is published under `lock`, then read only
    // through the registry or on the client thread.
    private var clientThread: Thread?
    private var clientModes: [String] = []
    private var isStopped = false


    // MARK: - Registry

    /// An ephemeral configuration whose requests to ``host`` are served by this protocol.
    static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HeldResponseURLProtocol.self]

        return configuration
    }

    /// The URL of a request to ``host`` with the given path.
    ///
    /// Each request in flight needs its own path.
    static func url(path: String) -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = path

        guard let url = components.url else {
            preconditionFailure("Failed to build a held-response URL for path \(path)")
        }

        return url
    }

    /// Returns an expectation that is fulfilled once the request for `url` starts loading.
    static func expectLoadingStarted(for url: URL, in testCase: XCTestCase) -> XCTestExpectation {
        let expectation = testCase.expectation(description: "Request \(url.path) started loading")

        lock.lock()
        loadingStarted[url.path] = expectation
        lock.unlock()

        return expectation
    }

    /// Delivers the held response for `url`.
    ///
    /// Returns `false` if no request for `url` is loading.
    static func releaseResponse(for url: URL) -> Bool {
        lock.lock()
        let held = heldRequests.removeValue(forKey: url.path)
        lock.unlock()

        return held?.scheduleResponse() ?? false
    }

    /// Forgets every held request and pending expectation.
    static func reset() {
        lock.lock()
        loadingStarted.removeAll()
        heldRequests.removeAll()
        lock.unlock()
    }


    // MARK: - URLProtocol methods

    override static func canInit(with request: URLRequest) -> Bool {
        request.url?.host == host
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        clientThread = Thread.current
        clientModes = [RunLoop.Mode.default.rawValue]

        if let currentMode = RunLoop.current.currentMode, currentMode != .default {
            clientModes.append(currentMode.rawValue)
        }

        let path = request.url?.path ?? ""

        Self.lock.lock()
        Self.heldRequests[path] = self
        let started = Self.loadingStarted.removeValue(forKey: path)
        Self.lock.unlock()

        started?.fulfill()
    }

    override func stopLoading() {
        isStopped = true

        let path = request.url?.path ?? ""

        Self.lock.lock()
        if Self.heldRequests[path] === self {
            Self.heldRequests[path] = nil
        }
        Self.lock.unlock()
    }


    // MARK: - Response delivery

    private func scheduleResponse() -> Bool {
        guard let clientThread else {
            return false
        }

        perform(
            #selector(deliverResponse),
            on: clientThread,
            with: nil,
            waitUntilDone: false,
            modes: clientModes
        )

        return true
    }

    @objc
    private func deliverResponse() {
        guard
            !isStopped,
            let url = request.url,
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": "0"])
        else {
            return
        }

        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
}
