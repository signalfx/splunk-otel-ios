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

    private struct RequestState {
        var loadingStarted: [String: XCTestExpectation] = [:]
        var heldRequests: [String: HeldResponseURLProtocol] = [:]
    }

    /// Synchronizes pending expectations and held requests.
    ///
    /// Callers fulfill expectations and schedule delivery after releasing the lock.
    private final class RequestRegistry: @unchecked Sendable {

        private let lock = NSLock()
        private var state = RequestState()

        func withState<Result>(_ body: (inout RequestState) -> Result) -> Result {
            lock.withLock {
                body(&state)
            }
        }
    }

    private static let registry = RequestRegistry()

    // Written in `startLoading()` before the instance is published in the registry, then read only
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

        registry.withState { $0.loadingStarted[url.path] = expectation }

        return expectation
    }

    /// Delivers the held response for `url`.
    ///
    /// Returns `false` if no request for `url` is loading.
    static func releaseResponse(for url: URL) -> Bool {
        let held = registry.withState { $0.heldRequests.removeValue(forKey: url.path) }

        return held?.scheduleResponse() ?? false
    }

    /// Forgets every held request and pending expectation.
    static func reset() {
        registry.withState { $0 = RequestState() }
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

        let started = Self.registry.withState { state in
            state.heldRequests[path] = self
            return state.loadingStarted.removeValue(forKey: path)
        }

        started?.fulfill()
    }

    override func stopLoading() {
        isStopped = true

        let path = request.url?.path ?? ""

        Self.registry.withState { state in
            if state.heldRequests[path] === self {
                state.heldRequests[path] = nil
            }
        }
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
