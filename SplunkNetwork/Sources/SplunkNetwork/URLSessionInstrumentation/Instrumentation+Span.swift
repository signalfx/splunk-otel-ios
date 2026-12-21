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
import Foundation
import OpenTelemetryApi
@_spi(SplunkInternal) import SplunkCommon

/// Starts an HTTP span for a URL request.
///
/// - Parameter request: The URL request to create a span for.
/// - Returns: The created span, or `nil` if the request should not be instrumented.
func startHttpSpan(request: URLRequest?) -> Span? {
    guard let request, let url = request.url else {
        return nil
    }

    if InternalNetworkRequestMarker.isMarked(request) {
        NetworkInstrumentationManager.shared.logger.log(level: .debug) {
            "URL excluded as an internal SDK request \(url.absoluteString)"
        }
        return nil
    }

    if !(url.scheme?.lowercased().starts(with: "http") ?? false) {
        return nil
    }
    let method = request.httpMethod ?? "_OTHER"
    let body = request.httpBody
    let length = body?.count ?? 0

    let manager = NetworkInstrumentationManager.shared

    // Filter using excludedEndpoints, backend URLs
    if let excludedEndpoints = manager.getModule()?.excludedEndpoints,
        shouldExcludeURL(url, excludedEndpoints: excludedEndpoints)
    {
        manager.logger.log(level: .debug) {
            "Should Not Instrument Backend URL \(url.absoluteString)"
        }

        return nil
    }

    // Filter using ignoreURLs API
    if let ignoreURLs = manager.getModule()?.getIgnoreURLs(),
        ignoreURLs.matches(url: url)
    {
        manager.logger.log(level: .debug) {
            "URL excluded via IgnoreURLs API \(url.absoluteString)"
        }

        return nil
    }

    let sharedState = manager.getModule()?.sharedState
    let tracer = OpenTelemetry.instance
        .tracerProvider
        .get(
            instrumentationName: NetworkInstrumentationConstants.instrumentationName,
            instrumentationVersion: sharedState?.agentVersion
        )

    let span = startNetworkSpan(tracer: tracer, method: method, sharedState: sharedState)
    addDataToSpan(url: url, method: method, length: length, span: span)
    addCapturedRequestHeaders(from: request, to: span)

    return span
}

private func startNetworkSpan(tracer: any Tracer, method: String, sharedState: (any AgentSharedState)?) -> Span {
    let spanName = NetworkInstrumentationConstants.httpSpanNamePrefix + method
    let spanBuilder = tracer.spanBuilder(spanName: spanName)
    let startTime = Date()
    spanBuilder.setStartTime(time: startTime)

    let snapshot = sharedState.map {
        NetworkSpanSessionSnapshot(sessionId: $0.currentSessionId, spanName: spanName, startTime: startTime)
    }
    // Samplers and standalone providers also see a present ID on the builder.
    if let sessionID = snapshot?.sessionId {
        spanBuilder.setAttribute(key: NetworkSpanAttributeKeys.sessionId, value: sessionID)
    }

    return NetworkSpanSessionSnapshot.withValue(snapshot) {
        spanBuilder.startSpan()
    }
}

/// Ends an HTTP span for a completed URL session task or an instrumentation timeout.
///
/// - Parameters:
///   - span: The span to end.
///   - task: The completed URL session task. Omit this for timeout finalization because the task
///     may still be active and unsafe to read concurrently.
///   - fallbackResponse: A response supplied by the completion handler when the task has no response.
///   - fallbackError: An error supplied by the completion handler when the task has no error.
///   - errorTypeOverride: An optional error type to use when the instrumentation detects an error.
///   - errorMessageOverride: An optional error message to use when the instrumentation detects an error.
///   - endTime: An explicit end time, used by instrumentation timeout finalization.
func endHttpSpan(
    span: Span,
    task: URLSessionTask? = nil,
    fallbackResponse: URLResponse? = nil,
    fallbackError: Error? = nil,
    errorTypeOverride: String? = nil,
    errorMessageOverride: String? = nil,
    endTime: Date? = nil
) {
    let httpResponse = task?.response as? HTTPURLResponse ?? fallbackResponse as? HTTPURLResponse
    if let httpResponse {
        span.clearAndSetAttribute(key: SemanticConventions.Http.responseStatusCode, value: httpResponse.statusCode)
        for (key, val) in httpResponse.allHeaderFields {
            if let keyStr = key as? String,
                let valStr = val as? String,
                keyStr.caseInsensitiveCompare("server-timing") == .orderedSame,
                valStr.contains("traceparent")
            {
                addLinkToSpan(span: span, valStr: valStr)
            }
        }

        setResponseBodySize(httpResponse.expectedContentLength, on: span)

        // Try to capture IP address from the response/connection
        // Update network.peer.address with actual IP if we can get it
        if let ipAddress = getIPAddressFromResponse(httpResponse) {
            span.clearAndSetAttribute(key: SemanticConventions.Network.peerAddress, value: ipAddress)
        }

        if let protocolVersion = determineHTTPProtocolVersion(httpResponse) {
            span.clearAndSetAttribute(key: SemanticConventions.Network.protocolVersion, value: protocolVersion)
        }

        addCapturedResponseHeaders(from: httpResponse, to: span)
    }

    if let error = fallbackError ?? task?.error {
        span.clearAndSetAttribute(key: NetworkSpanAttributeKeys.error, value: true)
        let errorMessage = error.localizedDescription
        let errorType = String(describing: type(of: error))
        span.clearAndSetAttribute(key: SemanticConventions.Error.message, value: errorMessage)
        span.clearAndSetAttribute(key: SemanticConventions.Error.type, value: errorType)

        NetworkInstrumentationManager.shared.logger.log(level: .error) {
            "Error: \(errorMessage)"
        }
    }
    else if let errorTypeOverride, let errorMessageOverride {
        span.clearAndSetAttribute(key: NetworkSpanAttributeKeys.error, value: true)
        span.clearAndSetAttribute(key: SemanticConventions.Error.message, value: errorMessageOverride)
        span.clearAndSetAttribute(key: SemanticConventions.Error.type, value: errorTypeOverride)

        NetworkInstrumentationManager.shared.logger.log(level: .error) {
            "Error: \(errorMessageOverride)"
        }
    }

    if let task, task.countOfBytesSent != 0 {
        span.clearAndSetAttribute(key: SemanticConventions.Http.requestBodySize, value: Int(task.countOfBytesSent))
    }
    if let endTime {
        span.end(time: endTime)
    }
    else {
        span.end()
    }
}

private func setResponseBodySize(_ expectedLength: Int64, on span: Span) {
    // URLResponse uses a negative value when the expected response length is unknown.
    // Do not emit that sentinel as a body size; the attribute represents bytes.
    guard expectedLength >= 0 else {
        return
    }

    span.clearAndSetAttribute(key: SemanticConventions.Http.responseBodySize, value: Int(expectedLength))
}

/// Adds HTTP request data as attributes to a span.
///
/// - Parameters:
///   - url: The request URL.
///   - method: The HTTP method.
///   - length: The request body length.
///   - span: The span to add attributes to.
func addDataToSpan(url: URL, method: String, length: Int, span: Span) {
    span.clearAndSetAttribute(key: SemanticConventions.Http.requestBodySize, value: length)
    span.clearAndSetAttribute(key: SemanticConventions.Http.requestMethod, value: method)
    span.clearAndSetAttribute(key: NetworkSpanAttributeKeys.component, value: NetworkSpanAttributeValues.component)

    span.clearAndSetAttribute(key: SemanticConventions.Url.path, value: url.path)
    span.clearAndSetAttribute(key: SemanticConventions.Url.query, value: url.query ?? "")
    if let scheme = url.scheme {
        span.clearAndSetAttribute(key: SemanticConventions.Url.scheme, value: scheme)
    }

    if let host = url.host {
        span.clearAndSetAttribute(key: SemanticConventions.Server.address, value: host)
        // Preload with host in case IP cannot be determined
        span.clearAndSetAttribute(key: SemanticConventions.Network.peerAddress, value: host)
    }

    if let port = url.port {
        span.clearAndSetAttribute(key: SemanticConventions.Network.peerPort, value: port)
    }
    else {
        let defaultPort = url.scheme?.lowercased() == "https" ? 443 : 80
        span.clearAndSetAttribute(key: SemanticConventions.Network.peerPort, value: defaultPort)
    }

    if let scheme = url.scheme?.lowercased() {
        span.clearAndSetAttribute(key: SemanticConventions.Network.protocolName, value: scheme)
    }

    span.clearAndSetAttribute(key: SemanticConventions.Url.full, value: url.absoluteString)
}

/// Adds configured request headers as span attributes.
///
/// Only headers whose lowercased names appear in the module's `capturedRequestHeaders`
/// set are captured. Each matching header is stored using ``NetworkSpanAttributeKeys/requestHeader(_:)``.
func addCapturedRequestHeaders(from request: URLRequest, to span: Span) {
    let headerNames = NetworkInstrumentationManager.shared.getModule()?.getCapturedRequestHeaders() ?? []

    guard !headerNames.isEmpty else {
        return
    }

    for headerName in headerNames {
        if let value = request.value(forHTTPHeaderField: headerName) {
            span.clearAndSetAttribute(key: NetworkSpanAttributeKeys.requestHeader(headerName), value: value)
        }
    }
}

/// Adds configured response headers as span attributes.
///
/// Only headers whose lowercased names appear in the module's `capturedResponseHeaders`
/// set are captured. Each matching header is stored using ``NetworkSpanAttributeKeys/responseHeader(_:)``.
func addCapturedResponseHeaders(from response: HTTPURLResponse, to span: Span) {
    let headerNames = NetworkInstrumentationManager.shared.getModule()?.getCapturedResponseHeaders() ?? []

    guard !headerNames.isEmpty else {
        return
    }

    for headerName in headerNames {
        if let value = response.value(forHTTPHeaderField: headerName) {
            span.clearAndSetAttribute(key: NetworkSpanAttributeKeys.responseHeader(headerName), value: value)
        }
    }
}
