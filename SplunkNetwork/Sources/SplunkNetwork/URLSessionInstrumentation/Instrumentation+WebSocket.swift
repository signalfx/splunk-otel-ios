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
import ObjectiveC.runtime
import OpenTelemetryApi
@_spi(SplunkInternal) import SplunkCommon

/// Only the address of this byte is used as the associated-object key.
private var webSocketHandshakeKey: UInt8 = 0

private enum WebSocketTelemetry {
    static let spanName = "WebSocket connect"
    static let protocolName = "websocket"
    static let cancelled = "cancelled"
    static let handshakeFailed = "websocket.handshake_failed"
}

/// Intercepts the three Foundation WebSocket factories without modifying the handshake request.
///
/// Use the caller's URL because Foundation can expose a rewritten HTTP(S) request on the task.
func swizzleWebSocketTaskCreation() {
    let urlSelector = #selector(URLSession.webSocketTask(with:) as (URLSession) -> (URL) -> URLSessionWebSocketTask)
    let requestSelector = #selector(URLSession.webSocketTask(with:) as (URLSession) -> (URLRequest) -> URLSessionWebSocketTask)
    let protocolsSelector = #selector(URLSession.webSocketTask(with:protocols:))

    for selector in [urlSelector, requestSelector] {
        guard let method = class_getInstanceMethod(URLSession.self, selector) else {
            continue
        }

        let original = unsafeBitCast(method_getImplementation(method), to: (@convention(c) (URLSession, Selector, NSObject) -> URLSessionWebSocketTask).self)
        let hook: @convention(block) (URLSession, NSObject) -> URLSessionWebSocketTask = { session, argument in
            let task = original(session, selector, argument)
            let url = (argument as? URL) ?? (argument as? URLRequest)?.url
            observeWebSocketHandshake(task, url: url, in: session)
            return task
        }
        method_setImplementation(method, imp_implementationWithBlock(hook))
    }

    guard let method = class_getInstanceMethod(URLSession.self, protocolsSelector) else {
        return
    }

    let original = unsafeBitCast(
        method_getImplementation(method),
        to: (@convention(c) (URLSession, Selector, NSURL, NSArray) -> URLSessionWebSocketTask).self
    )
    let hook: @convention(block) (URLSession, NSURL, NSArray) -> URLSessionWebSocketTask = { session, url, protocols in
        let task = original(session, protocolsSelector, url, protocols)
        observeWebSocketHandshake(task, url: url as URL, in: session)
        return task
    }
    method_setImplementation(method, imp_implementationWithBlock(hook))
}

private func observeWebSocketHandshake(_ task: URLSessionWebSocketTask, url: URL?, in session: URLSession) {
    guard let url,
        let scheme = url.scheme?.lowercased(), scheme == "ws" || scheme == "wss",
        let module = NetworkInstrumentationManager.shared.getModule(),
        !module.getIgnoreURLs().matches(url: url),
        !shouldExcludeURL(url, excludedEndpoints: module.excludedEndpoints ?? []),
        session.configuration.identifier == nil,
        objc_getAssociatedObject(task, &webSocketHandshakeKey) == nil,
        let taskClass = object_getClass(task),
        WebSocketResumeHooks.shared.install(on: taskClass)
    else {
        return
    }

    let handshake = WebSocketHandshake(url: url, sessionDelegate: session.delegate as? URLSessionTaskDelegate)
    objc_setAssociatedObject(task, &webSocketHandshakeKey, handshake, .OBJC_ASSOCIATION_RETAIN)
}

/// Installs a class-local hook on each concrete task class seen by the factories.
private final class WebSocketResumeHooks {
    static let shared = WebSocketResumeHooks()

    private let lock = NSLock()
    private var installedClasses = Set<ObjectIdentifier>()

    func install(on taskClass: AnyClass) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        let identifier = ObjectIdentifier(taskClass)
        if installedClasses.contains(identifier) {
            return true
        }

        let selector = #selector(URLSessionTask.resume)
        guard let method = class_getInstanceMethod(taskClass, selector) else {
            return false
        }

        let original = unsafeBitCast(method_getImplementation(method), to: (@convention(c) (URLSessionTask, Selector) -> Void).self)
        let hook: @convention(block) (URLSessionTask) -> Void = { task in
            let handshake = objc_getAssociatedObject(task, &webSocketHandshakeKey) as? WebSocketHandshake
            handshake?.start(task: task)
            original(task, selector)
        }
        class_replaceMethod(taskClass, selector, imp_implementationWithBlock(hook), method_getTypeEncoding(method))
        installedClasses.insert(identifier)
        return true
    }
}

/// Keeps handshake state on the task so assigning a delegate after creation does not replace it.
private final class WebSocketHandshake {
    private let url: URL
    private weak var sessionDelegate: URLSessionTaskDelegate?
    private let lock = NSLock()
    private var startContext: (time: Date, parent: SpanContext?)?
    private var finished = false

    init(url: URL, sessionDelegate: URLSessionTaskDelegate?) {
        self.url = url
        self.sessionDelegate = sessionDelegate
    }

    func start(task: URLSessionTask) {
        lock.lock()
        defer { lock.unlock() }

        guard startContext == nil, task.state == .suspended else {
            return
        }

        startContext = (Date(), OpenTelemetry.instance.contextProvider.activeSpan?.context)
        // Install before resuming so Foundation still allows changing the delegate.
        // The lock keeps concurrent resumes from starting before delegate installation.
        task.delegate = WebSocketHandshakeObserver(
            handshake: self,
            taskDelegate: task.delegate,
            sessionDelegate: sessionDelegate
        )
    }

    func finish(task: URLSessionTask, opened: Bool, error: Error?) {
        lock.lock()
        guard !finished, let startContext else {
            lock.unlock()
            return
        }

        finished = true
        lock.unlock()

        guard let module = NetworkInstrumentationManager.shared.getModule() else {
            return
        }

        let tracer = OpenTelemetry.instance.tracerProvider.get(
            instrumentationName: NetworkInstrumentationConstants.instrumentationName,
            instrumentationVersion: module.sharedState?.agentVersion
        )
        let builder = tracer.spanBuilder(spanName: WebSocketTelemetry.spanName)
            .setSpanKind(spanKind: .client)
            .setStartTime(time: startContext.time)
        if let parent = startContext.parent {
            builder.setParent(parent)
        }
        else {
            builder.setNoParent()
        }

        let span = builder.startSpan()

        span.clearAndSetAttribute(key: NetworkSpanAttributeKeys.component, value: NetworkSpanAttributeValues.component)
        span.clearAndSetAttribute(key: SemanticConventions.Network.protocolName, value: WebSocketTelemetry.protocolName)
        if let host = url.host {
            span.clearAndSetAttribute(key: SemanticConventions.Server.address, value: host)
        }

        if let scheme = url.scheme {
            span.clearAndSetAttribute(key: SemanticConventions.Url.scheme, value: scheme)
        }

        if let sessionID = module.sharedState?.sessionId {
            span.clearAndSetAttribute(key: NetworkSpanAttributeKeys.sessionId, value: sessionID)
        }

        if let response = task.response as? HTTPURLResponse {
            span.clearAndSetAttribute(key: SemanticConventions.Http.responseStatusCode, value: response.statusCode)
        }

        recordOutcome(opened: opened, error: error, on: span)
        span.end()
    }

    private func recordOutcome(opened: Bool, error: Error?, on span: Span) {
        guard !opened else {
            span.status = .ok
            return
        }

        let urlError = error as? URLError
        let cancelled = urlError?.code == .cancelled
        let errorType = urlError.map { String($0.code.rawValue) } ?? WebSocketTelemetry.handshakeFailed
        span.clearAndSetAttribute(key: SemanticConventions.Error.type, value: cancelled ? WebSocketTelemetry.cancelled : errorType)
        if !cancelled {
            span.clearAndSetAttribute(key: NetworkSpanAttributeKeys.error, value: true)
            span.status = .error(description: WebSocketTelemetry.handshakeFailed)
        }
    }
}


/// Intercepts handshake callbacks while preserving the task delegate's precedence.
///
/// Foundation owns this observer through task completion and dispatches callbacks on its
/// delegate queue. The forwarded delegates are set once and handshake state uses a lock.
private final class WebSocketHandshakeObserver: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    private let handshake: WebSocketHandshake
    /// Preserves Foundation's strong retention of the application's task delegate.
    private let taskCallbackTarget: URLSessionTaskDelegate?
    private weak var sessionDelegate: URLSessionTaskDelegate?

    init(handshake: WebSocketHandshake, taskDelegate: URLSessionTaskDelegate?, sessionDelegate: URLSessionTaskDelegate?) {
        self.handshake = handshake
        taskCallbackTarget = taskDelegate
        self.sessionDelegate = sessionDelegate
    }

    override func responds(to selector: Selector?) -> Bool {
        super.responds(to: selector) || taskCallbackTarget?.responds(to: selector) == true
    }

    override func forwardingTarget(for selector: Selector?) -> Any? {
        if let taskCallbackTarget, taskCallbackTarget.responds(to: selector) {
            return taskCallbackTarget
        }

        // Foundation sends optional methods that the task delegate does not handle
        // to the session delegate.
        return super.forwardingTarget(for: selector)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol negotiatedProtocol: String?) {
        handshake.finish(task: webSocketTask, opened: true, error: nil)
        let taskCallback = (taskCallbackTarget as? URLSessionWebSocketDelegate)?.urlSession(_:webSocketTask:didOpenWithProtocol:)
        let sessionCallback = (sessionDelegate as? URLSessionWebSocketDelegate)?.urlSession(_:webSocketTask:didOpenWithProtocol:)
        (taskCallback ?? sessionCallback)?(session, webSocketTask, negotiatedProtocol)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        handshake.finish(task: task, opened: false, error: error)
        let callback = taskCallbackTarget?.urlSession(_:task:didCompleteWithError:) ?? sessionDelegate?.urlSession(_:task:didCompleteWithError:)
        callback?(session, task, error)
    }
}
