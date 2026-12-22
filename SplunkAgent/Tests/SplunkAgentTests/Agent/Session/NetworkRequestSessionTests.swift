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

import OpenTelemetryApi
import OpenTelemetrySdk
import XCTest

@testable import SplunkAgent
@testable import SplunkNetwork
@testable import SplunkOpenTelemetry

/// Checks which session a URLSession request uses when session state changes during span start or in flight.
///
/// The requests go through the real network instrumentation and the agent's trace pipeline, including the
/// session policy stage. Only the background exporter is replaced by a recorder.
final class NetworkRequestSessionTests: XCTestCase {

    // MARK: - Static constants

    private static let resources = DefaultResources(
        appName: "NetworkRequestSessionTests",
        appVersion: "1.0",
        appPreviousVersion: nil,
        appBuild: "1",
        appDeploymentEnvironment: "test",
        agentHybridType: nil,
        agentVersion: "test",
        deviceID: "device",
        deviceModelIdentifier: "iPhone",
        deviceManufacturer: "Apple",
        osName: "iOS",
        osVersion: "test",
        osDescription: "test",
        osType: "darwin"
    )


    // MARK: - Tests

    func testRequestWithoutSessionDroppedAfterStart() throws {
        let fixture = try makeFixture()
        XCTAssertNil(fixture.session.currentSessionId)

        let sessionless = startHeldRequest(path: "/started-without-session", in: fixture)
        bringToForeground(fixture)
        let sessionId = try XCTUnwrap(fixture.session.currentSessionId)
        let withSession = startHeldRequest(path: "/started-with-session", in: fixture)

        // Both requests finish while the session exists.
        guard finish([sessionless, withSession], in: fixture) else {
            return
        }

        exportBufferedSpans(of: fixture)

        // The span ended after the session started, but it keeps the missing ID it started with.
        let sessionlessSpan = try XCTUnwrap(getCreationSpan(for: sessionless.task) as? ReadableSpan)
        XCTAssertTrue(sessionlessSpan.hasEnded)
        XCTAssertNil(sessionlessSpan.toSpanData().attributes[NetworkSpanAttributeKeys.sessionId])

        XCTAssertTrue(exportedSpans(for: sessionless.url, in: fixture).isEmpty)

        let exported = exportedSpans(for: withSession.url, in: fixture)
        XCTAssertEqual(exported.count, 1)
        XCTAssertEqual(exported.first?.attributes[NetworkSpanAttributeKeys.sessionId], .string(sessionId))
    }

    /// A session that starts while a request's span is being started does not reach the span.
    ///
    /// The agent's span processor found no session for the span, and the network module's own session
    /// attribute must not be written after that decision.
    func testSessionCreatedDuringSpanStartIsNotWritten() throws {
        let fixture = try makeFixture()
        XCTAssertNil(fixture.session.currentSessionId)

        // Runs after the agent's processors: the session starts between their decision and the module's
        // remaining attribute writes.
        let activation = SpanStartActionProcessor { [activity = fixture.activity, session = fixture.session] in
            activity.activity = .active
            session.createSessionForActivationIfNeeded(isActive: activity.read() == .active)
        }
        let tracerProvider = try XCTUnwrap(fixture.traceProcessor.tracerProvider as? TracerProviderSdk)
        tracerProvider.addSpanProcessor(activation)

        let request = startHeldRequest(path: "/started-during-activation", in: fixture)
        let sessionId = try XCTUnwrap(fixture.session.currentSessionId)
        XCTAssertTrue(activation.didRun)

        guard finish([request], in: fixture) else {
            return
        }

        exportBufferedSpans(of: fixture)

        let span = try XCTUnwrap(getCreationSpan(for: request.task) as? ReadableSpan)
        XCTAssertNotEqual(span.toSpanData().attributes[NetworkSpanAttributeKeys.sessionId], .string(sessionId))
        XCTAssertNil(span.toSpanData().attributes[NetworkSpanAttributeKeys.sessionId])
        XCTAssertTrue(exportedSpans(for: request.url, in: fixture).isEmpty)
    }

    func testRequestKeepsSessionThatRotatesDuringSpanStart() throws {
        let fixture = try makeFixture()
        bringToForeground(fixture)
        let sessionId = try XCTUnwrap(fixture.session.currentSessionId)

        let rotation = SpanStartActionProcessor { [session = fixture.session] in
            session.rotateSession()
        }
        let tracerProvider = try XCTUnwrap(fixture.traceProcessor.tracerProvider as? TracerProviderSdk)
        tracerProvider.addSpanProcessor(rotation)

        let request = startHeldRequest(path: "/rotated-during-span-start", in: fixture)
        XCTAssertTrue(rotation.didRun)
        XCTAssertNotEqual(fixture.session.currentSessionId, sessionId)
        guard finish([request], in: fixture) else {
            return
        }

        exportBufferedSpans(of: fixture)
        let exported = exportedSpans(for: request.url, in: fixture)
        XCTAssertEqual(exported.count, 1)
        XCTAssertEqual(exported.first?.attributes[NetworkSpanAttributeKeys.sessionId], .string(sessionId))
    }

    func testRequestStaysSessionlessWhenSamplerActivatesApp() throws {
        // A request start is later than the session start, so leaked activity would move it.
        let sessionStart = Date(timeIntervalSinceNow: -60)
        let interceptor = SpanNameRecorder()
        let recordInterceptedSpan: SplunkSpanInterceptor = { span in
            interceptor.record([span])
            return span
        }
        let fixture = try makeFixture(clock: { sessionStart }, spanInterceptor: recordInterceptedSpan)
        XCTAssertNil(fixture.session.currentSessionId)

        let method = "OPTIONS"
        let sessionKey = NetworkSpanAttributeKeys.sessionId
        let tracerProvider = try XCTUnwrap(fixture.traceProcessor.tracerProvider as? TracerProviderSdk)
        let activation = installSamplingAction(
            for: method,
            on: tracerProvider
        ) { [activity = fixture.activity, session = fixture.session] attributes in
            XCTAssertNil(attributes[sessionKey])
            activity.activity = .active
            session.createSessionForActivationIfNeeded(isActive: activity.read() == .active)
            return SpanSamplingActionSampler.Result(
                isSampled: true,
                attributes: [sessionKey: .string("0123456789abcdef0123456789abcdef")]
            )
        }

        let sessionless = startHeldRequest(path: "/sampler-activated", method: method, in: fixture)
        XCTAssertTrue(activation.didRun)
        let sessionId = try XCTUnwrap(fixture.session.currentSessionId)
        let sessionlessSpan = try creationSpanData(for: sessionless)
        XCTAssertGreaterThan(sessionlessSpan.startTime, sessionStart)
        XCTAssertEqual(fixture.session.currentSessionLastActivity, sessionStart)

        let control = startHeldRequest(path: "/sampler-activation-control", in: fixture)
        let controlSpan = try creationSpanData(for: control)
        XCTAssertGreaterThan(controlSpan.startTime, sessionStart)
        XCTAssertEqual(fixture.session.currentSessionLastActivity, controlSpan.startTime)

        guard finish([sessionless, control], in: fixture) else {
            return
        }

        exportBufferedSpans(of: fixture)
        try assertSessionlessRequestDropped(sessionlessSpan, control: controlSpan, sessionId: sessionId, interceptor: interceptor, in: fixture)
    }
}

extension NetworkRequestSessionTests {

    // MARK: - Fixture

    func makeFixture(
        clock: @escaping @Sendable () -> Date = { Date() },
        spanInterceptor: SplunkSpanInterceptor? = nil
    ) throws -> NetworkSessionFixture {
        let originalTracerProvider = OpenTelemetry.instance.tracerProvider

        // The application was launched in the background, so activation creates no session.
        let activity = ApplicationActivityStub(.background)
        let notificationCenter = NotificationCenter()
        let session = DefaultSession(
            sessionsModel: SessionsModel(storage: UserDefaultsStorageTestBuilder.buildCleanStorage(named: "NetworkRequestSessionTests")),
            allowBackgroundSessionCreation: false,
            clock: clock,
            notificationCenter: notificationCenter,
            applicationActivity: activity.read
        )
        let agent = try AgentTestBuilder.build(
            with: ConfigurationTestBuilder.buildDefault(),
            session: session
        )

        // The agent's trace pipeline, registered as the global tracer provider, as at install.
        let exporter = RecordingTraceExporter()
        let traceProcessor = OTLPTraceProcessor(
            backgroundTraceExporter: exporter,
            resources: Self.resources,
            runtimeAttributes: agent.runtimeAttributes,
            globalAttributes: { [:] },
            debugEnabled: false,
            spanInterceptor: spanInterceptor,
            activityTracker: agent.currentSession,
            enforcesSessionPolicy: true
        )

        let networkModule = NetworkInstrumentation()
        networkModule.install(with: NetworkInstrumentationConfiguration(), remoteConfiguration: nil)
        networkModule.sharedState = agent.sharedState

        let urlSession = URLSession(configuration: HeldResponseURLProtocol.configuration())

        addTeardownBlock { [agent] in
            defer { withExtendedLifetime(agent) {} }
            urlSession.invalidateAndCancel()
            networkModule.uninstall()
            HeldResponseURLProtocol.reset()
            OpenTelemetry.registerTracerProvider(tracerProvider: originalTracerProvider)
        }

        let endedSpans = EndedSpanRecorder()
        let tracerProvider = try XCTUnwrap(traceProcessor.tracerProvider as? TracerProviderSdk)
        tracerProvider.addSpanProcessor(endedSpans)

        return NetworkSessionFixture(
            activity: activity,
            notificationCenter: notificationCenter,
            session: session,
            agent: agent,
            traceProcessor: traceProcessor,
            exporter: exporter,
            endedSpans: endedSpans,
            networkModule: networkModule,
            urlSession: urlSession
        )
    }


    // MARK: - Lifecycle

    /// Brings the application to the foreground the way UIKit reports it after a background launch.
    func bringToForeground(_ fixture: NetworkSessionFixture) {
        // UIKit reports the background state until the application becomes active.
        fixture.notificationCenter.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        fixture.activity.activity = .active
        fixture.notificationCenter.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    }


    // MARK: - Requests

    /// Starts a request and returns once it is loading.
    ///
    /// The response is held until ``finish(_:in:)``.
    func startHeldRequest(path: String, method: String = "GET", in fixture: NetworkSessionFixture) -> HeldRequest {
        let url = HeldResponseURLProtocol.url(path: path)
        let loadingStarted = HeldResponseURLProtocol.expectLoadingStarted(for: url, in: self)
        let completed = expectation(description: "Request \(path) completed")

        var request = URLRequest(url: url)
        request.httpMethod = method
        let task = fixture.urlSession.dataTask(with: request) { _, _, _ in
            completed.fulfill()
        }
        task.resume()

        wait(for: [loadingStarted], timeout: 5)

        return HeldRequest(url: url, task: task, completed: completed)
    }

    private func creationSpanData(for request: HeldRequest) throws -> SpanData {
        try XCTUnwrap(getCreationSpan(for: request.task) as? ReadableSpan).toSpanData()
    }

    /// Delivers the held responses and waits for each request's span to reach the batch.
    func finish(_ requests: [HeldRequest], in fixture: NetworkSessionFixture) -> Bool {
        let spanIds = requests.compactMap { getCreationSpan(for: $0.task)?.context.spanId }
        guard spanIds.count == requests.count else {
            XCTFail("A held request did not have a span")

            return false
        }

        for request in requests {
            guard HeldResponseURLProtocol.releaseResponse(for: request.url) else {
                XCTFail("No held response for \(request.url.path)")

                return false
            }
        }

        let completed = XCTWaiter.wait(for: requests.map(\.completed), timeout: 5)
        guard completed == .completed else {
            XCTFail("The request completion handlers did not run: \(completed)")

            return false
        }

        // The recorder runs after the batch processor. Reaching it also proves that a span
        // which the session policy will drop was observed before flushing the batch.
        let ended = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                let spans = fixture.endedSpans.spans

                return spanIds.allSatisfy { id in spans.contains { $0.spanId == id } }
            },
            object: nil
        )
        let result = XCTWaiter.wait(for: [ended], timeout: 5)
        XCTAssertEqual(result, .completed, "The request spans did not reach the batch")

        return result == .completed
    }


    // MARK: - Export

    /// Drains the in-memory batch through the session policy into the recording exporter.
    func exportBufferedSpans(of fixture: NetworkSessionFixture) {
        let drained = expectation(description: "Buffered spans drained")
        fixture.traceProcessor.persistBufferedSpans(timeout: 5) { succeeded in
            XCTAssertTrue(succeeded, "The trace batch could not be drained.")
            drained.fulfill()
        }

        wait(for: [drained], timeout: 10)
    }

    func exportedSpans(for url: URL, in fixture: NetworkSessionFixture) -> [SpanData] {
        fixture.exporter.spans.filter { span in
            span.attributes[SemanticConventions.Url.full.rawValue] == .string(url.absoluteString)
        }
    }

    private func assertSessionlessRequestDropped(
        _ sessionless: SpanData,
        control: SpanData,
        sessionId: String,
        interceptor: SpanNameRecorder,
        in fixture: NetworkSessionFixture
    ) throws {
        let ended = try XCTUnwrap(fixture.endedSpans.spans.first { $0.spanId == sessionless.spanId })
        XCTAssertTrue(ended.hasEnded)
        XCTAssertNil(ended.attributes[NetworkSpanAttributeKeys.sessionId])
        XCTAssertFalse(interceptor.names.contains(sessionless.name))
        XCTAssertTrue(interceptor.names.contains(control.name))
        XCTAssertFalse(fixture.exporter.spans.contains { $0.spanId == sessionless.spanId })

        try assertExportedSession(sessionId, for: control.spanId, in: fixture)
    }
}


// MARK: - Fixture types

struct NetworkSessionFixture {
    let activity: ApplicationActivityStub
    let notificationCenter: NotificationCenter
    let session: DefaultSession
    // Retained because the span processor and the network module reference the agent's state weakly or unowned.
    let agent: SplunkRum
    let traceProcessor: OTLPTraceProcessor
    let exporter: RecordingTraceExporter
    let endedSpans: EndedSpanRecorder
    // Retained because the instrumentation manager holds the module weakly.
    let networkModule: NetworkInstrumentation
    let urlSession: URLSession
}

struct HeldRequest {
    let url: URL
    let task: URLSessionDataTask
    let completed: XCTestExpectation
}
