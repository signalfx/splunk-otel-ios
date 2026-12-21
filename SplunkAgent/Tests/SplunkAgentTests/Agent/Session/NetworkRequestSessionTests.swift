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
import SplunkCommon
import XCTest

@testable import SplunkAgent
@testable import SplunkNetwork
@testable import SplunkOpenTelemetry

/// Checks which session a URLSession request uses when a rotation happens during span start.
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

    func testRotationDuringSamplingKeepsStartingSession() throws {
        let fixture = try makeFixture()
        let firstId = fixture.session.currentSessionId
        let method = "HEAD"
        let tracerProvider = try XCTUnwrap(fixture.traceProcessor.tracerProvider as? TracerProviderSdk)
        let rotation = installSamplingAction(for: method, on: tracerProvider) { [session = fixture.session] attributes in
            XCTAssertEqual(attributes[NetworkSpanAttributeKeys.sessionId], .string(firstId))
            session.rotateSession()
            return nil
        }

        let request = startHeldRequest(path: "/rotated-during-sampling", method: method, in: fixture)
        let span = try XCTUnwrap(getCreationSpan(for: request.task))
        XCTAssertTrue(rotation.didRun)
        XCTAssertNotEqual(fixture.session.currentSessionId, firstId)

        guard finish([request], in: fixture) else {
            return
        }

        exportBufferedSpans(of: fixture)

        try assertExportedSession(firstId, for: span.context.spanId, in: fixture)
    }

    func testRotationDuringSpanStartKeepsTheStartingSession() throws {
        let fixture = try makeFixture()
        let firstId = fixture.session.currentSessionId

        let rotation = SpanStartActionProcessor { [session = fixture.session] in
            session.rotateSession()
        }
        let tracerProvider = try XCTUnwrap(fixture.traceProcessor.tracerProvider as? TracerProviderSdk)
        tracerProvider.addSpanProcessor(rotation)

        let request = startHeldRequest(path: "/started-during-rotation", in: fixture)
        XCTAssertTrue(rotation.didRun)
        XCTAssertNotEqual(fixture.session.currentSessionId, firstId)

        guard finish([request], in: fixture) else {
            return
        }

        exportBufferedSpans(of: fixture)

        let exported = exportedSpans(for: request.url, in: fixture)
        XCTAssertEqual(exported.count, 1)
        XCTAssertEqual(exported.first?.attributes[NetworkSpanAttributeKeys.sessionId], .string(firstId))
    }
}

extension NetworkRequestSessionTests {

    // MARK: - Fixture

    func installSamplingAction(
        for method: String,
        on tracerProvider: TracerProviderSdk,
        action: @escaping ([String: AttributeValue]) -> (any Decision)?
    ) -> SpanSamplingActionSampler {
        let original = tracerProvider.getActiveSampler()
        let sampler = SpanSamplingActionSampler(
            delegate: original,
            spanName: NetworkInstrumentationConstants.httpSpanNamePrefix + method,
            action: action
        )
        tracerProvider.updateActiveSampler(sampler)
        addTeardownBlock { tracerProvider.updateActiveSampler(original) }

        return sampler
    }

    func makeFixture() throws -> NetworkSessionFixture {
        let originalTracerProvider = OpenTelemetry.instance.tracerProvider

        let session = DefaultSession(
            sessionsModel: SessionsModel(storage: UserDefaultsStorageTestBuilder.buildCleanStorage(named: "NetworkRequestSessionTests")),
            notificationCenter: NotificationCenter(),
            applicationActivity: { .active },
            scheduleDeadline: { _, _ in nil }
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
            spanInterceptor: nil,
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
            session: session,
            agent: agent,
            traceProcessor: traceProcessor,
            exporter: exporter,
            endedSpans: endedSpans,
            networkModule: networkModule,
            urlSession: urlSession
        )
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

    func assertExportedSession(
        _ sessionId: String,
        for spanId: SpanId,
        in fixture: NetworkSessionFixture,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let exported = fixture.exporter.spans.filter { $0.spanId == spanId }
        XCTAssertEqual(exported.count, 1, file: file, line: line)
        let span = try XCTUnwrap(exported.first, file: file, line: line)
        XCTAssertEqual(span.attributes[NetworkSpanAttributeKeys.sessionId], .string(sessionId), file: file, line: line)
    }
}


// MARK: - Fixture types

struct NetworkSessionFixture {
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
