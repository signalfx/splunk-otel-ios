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
@testable import SplunkCustomTracking
@testable import SplunkNavigation
@testable import SplunkNetwork
@testable import SplunkOpenTelemetry

/// Checks which session a signal is exported under when a session boundary falls while it is in flight,
/// and that a caller-supplied `session.id` cannot choose the session of a screen span.
///
/// The signals go through the agent's trace pipeline: the attributes processor that stamps the session
/// at span start, the session policy and the interceptor stage. Only the background exporter is
/// replaced by a recorder.
final class SignalSessionBoundaryTests: XCTestCase {

    // MARK: - Static constants

    /// Has the shape of an ID the agent generates, so only the agent-only rule can reject it.
    private static let callerSessionId = "0123456789abcdef0123456789abcdef"

    private static let resources = DefaultResources(
        appName: "SignalSessionBoundaryTests",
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


    // MARK: - Network requests in flight

    /// A request that starts before a rotation and ends after it keeps the session it started in.
    func testRequestKeepsSessionAcrossRotation() throws {
        let fixture = try makeFixture()
        let startedIn = try XCTUnwrap(fixture.session.currentSessionId)

        let request = startHeldRequest(path: "/across-rotation", in: fixture)
        fixture.session.rotateSession()
        let rotatedTo = try XCTUnwrap(fixture.session.currentSessionId)
        XCTAssertNotEqual(rotatedTo, startedIn)

        finish([request], in: fixture)
        exportBufferedSpans(of: fixture)

        let exported = exportedSpans(for: request.url, in: fixture)
        XCTAssertEqual(exported.count, 1, "Exported: \(describe(fixture.exporter.spans))")
        XCTAssertEqual(
            exported.first?.attributes[NetworkSpanAttributeKeys.sessionId],
            .string(startedIn),
            "A request started in one session and finished after a rotation keeps the session it started in"
        )
    }

    /// A request that starts before the session ends is exported with the session it started in.
    func testRequestKeepsSessionAcrossEnd() throws {
        let fixture = try makeFixture()
        let startedIn = try XCTUnwrap(fixture.session.currentSessionId)

        let request = startHeldRequest(path: "/across-session-end", in: fixture)
        fixture.session.endSession()
        XCTAssertNil(fixture.session.currentSessionId)

        finish([request], in: fixture)
        exportBufferedSpans(of: fixture)

        let exported = exportedSpans(for: request.url, in: fixture)
        XCTAssertEqual(exported.count, 1, "A span that started with a session is not dropped when the session ends before it does")
        XCTAssertEqual(exported.first?.attributes[NetworkSpanAttributeKeys.sessionId], .string(startedIn))
    }


    // MARK: - Workflow spans in flight

    /// A workflow span that starts before a rotation keeps the session it started in.
    func testWorkflowKeepsSessionAcrossRotation() throws {
        let fixture = try makeFixture()
        let startedIn = try XCTUnwrap(fixture.session.currentSessionId)

        let workflow = CustomTrackingInternal().track("boundary-workflow")
        fixture.session.rotateSession()
        XCTAssertNotEqual(fixture.session.currentSessionId, startedIn)

        workflow.end()
        exportBufferedSpans(of: fixture)

        let exported = fixture.exporter.spans.filter { $0.name == "boundary-workflow" }
        XCTAssertEqual(exported.count, 1)
        XCTAssertEqual(exported.first?.attributes[SessionPolicySpanExporter.sessionIdKey], .string(startedIn))
    }


    // MARK: - Screen spans with a caller session ID

    /// A screen span tracked with no session is dropped.
    func testSessionlessScreenSpanDropped() throws {
        let fixture = try makeFixture()
        fixture.session.endSession()
        XCTAssertNil(fixture.session.currentSessionId)

        makeNavigationModule().track(screen: "NoSessionScreen", attributes: ["section": "main"])
        exportBufferedSpans(of: fixture)

        XCTAssertTrue(screenSpans(named: "NoSessionScreen", in: fixture).isEmpty)
    }

    /// A screen span tracked with no session is dropped, even with a caller `session.id`.
    ///
    /// The caller's `session.id` is set after the span starts. If it survived, it would pass the session
    /// policy, and the span would be exported.
    func testCallerIdScreenSpanDropped() throws {
        let fixture = try makeFixture()
        fixture.session.endSession()
        XCTAssertNil(fixture.session.currentSessionId)

        makeNavigationModule()
            .track(
                screen: "CallerIdScreen",
                attributes: ["session.id": Self.callerSessionId]
            )
        exportBufferedSpans(of: fixture)

        let exported = screenSpans(named: "CallerIdScreen", in: fixture)
        XCTAssertTrue(
            exported.isEmpty,
            "A screen span tracked with no session was exported under the caller's session.id \(Self.callerSessionId)"
        )
    }

    /// A caller's `session.id` and `session.previous_id` do not replace the values the agent stamped.
    ///
    /// The agent stamps them at span start; the caller's values are set after it.
    func testCallerIdKeepsAgentSession() throws {
        let fixture = try makeFixture()
        let agentSessionId = try XCTUnwrap(fixture.session.currentSessionId)

        makeNavigationModule()
            .track(
                screen: "CallerIdInSessionScreen",
                attributes: [
                    "session.id": Self.callerSessionId,
                    "session.previous_id": Self.callerSessionId
                ]
            )
        exportBufferedSpans(of: fixture)

        let exported = screenSpans(named: "CallerIdInSessionScreen", in: fixture)
        XCTAssertEqual(exported.count, 1)
        XCTAssertEqual(
            exported.first?.attributes[SessionPolicySpanExporter.sessionIdKey],
            .string(agentSessionId),
            "The screen span was exported under the caller's session.id instead of the agent's session"
        )
        XCTAssertNil(exported.first?.attributes["session.previous_id"], "The caller's session.previous_id reached the screen span")
    }


    // MARK: - Fixture

    private func makeFixture() throws -> BoundaryFixture {
        let originalTracerProvider = OpenTelemetry.instance.tracerProvider

        // Foreground-aware mode with an active app: activation creates session A at once on the main thread.
        let notificationCenter = NotificationCenter()
        let session = DefaultSession(
            sessionsModel: SessionsModel(storage: UserDefaultsStorageTestBuilder.buildCleanStorage(named: "SignalSessionBoundaryTests")),
            notificationCenter: notificationCenter,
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

        let endedSpans = EndedSpanRecorder()
        let tracerProvider = try XCTUnwrap(traceProcessor.tracerProvider as? TracerProviderSdk)
        tracerProvider.addSpanProcessor(endedSpans)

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

        return BoundaryFixture(
            session: session,
            agent: agent,
            traceProcessor: traceProcessor,
            exporter: exporter,
            endedSpans: endedSpans,
            networkModule: networkModule,
            urlSession: urlSession
        )
    }

    private func makeNavigationModule() -> SplunkNavigation.Navigation {
        let module = SplunkNavigation.Navigation()
        module.preferences = SplunkNavigation.Preferences(enableAutomatedTracking: false)

        return module
    }


    // MARK: - Requests

    /// Starts a GET request and returns once it is loading.
    ///
    /// The response is held until ``finish(_:)``.
    private func startHeldRequest(path: String, in fixture: BoundaryFixture) -> BoundaryHeldRequest {
        let url = HeldResponseURLProtocol.url(path: path)
        let loadingStarted = HeldResponseURLProtocol.expectLoadingStarted(for: url, in: self)
        let completed = expectation(description: "Request \(path) completed")

        let task = fixture.urlSession.dataTask(with: url) { _, _, _ in
            completed.fulfill()
        }
        task.resume()

        wait(for: [loadingStarted], timeout: 5)

        return BoundaryHeldRequest(url: url, task: task, completed: completed)
    }

    private func finish(_ requests: [BoundaryHeldRequest], in fixture: BoundaryFixture) {
        for request in requests {
            XCTAssertTrue(HeldResponseURLProtocol.releaseResponse(for: request.url), "No held response for \(request.url.path)")
        }

        wait(for: requests.map(\.completed), timeout: 5)

        // This processor runs after batching, so the flush includes the completed request.
        for request in requests {
            let ended = XCTNSPredicateExpectation(
                predicate: NSPredicate { _, _ in
                    fixture.endedSpans.spans.contains {
                        $0.attributes[SemanticConventions.Url.full.rawValue] == .string(request.url.absoluteString)
                    }
                },
                object: nil
            )
            wait(for: [ended], timeout: 5)
        }
    }


    // MARK: - Export

    /// Drains the in-memory batch through the session policy into the recording exporter.
    private func exportBufferedSpans(of fixture: BoundaryFixture) {
        let drained = expectation(description: "Buffered spans drained")
        let traceProcessor = fixture.traceProcessor

        DispatchQueue.global(qos: .utility)
            .async {
                if traceProcessor.forceFlushBufferedSpans(timeout: 5) == .success {
                    drained.fulfill()
                }
            }

        wait(for: [drained], timeout: 10)
    }

    private func exportedSpans(for url: URL, in fixture: BoundaryFixture) -> [SpanData] {
        fixture.exporter.spans.filter { span in
            span.attributes[SemanticConventions.Url.full.rawValue] == .string(url.absoluteString)
        }
    }

    private func describe(_ spans: [SpanData]) -> String {
        spans.map { span in
            "\(span.name) url=\(span.attributes[SemanticConventions.Url.full.rawValue]?.description ?? "-") "
                + "session=\(span.attributes[SessionPolicySpanExporter.sessionIdKey]?.description ?? "-")"
        }
        .joined(separator: "; ")
    }

    private func screenSpans(named screenName: String, in fixture: BoundaryFixture) -> [SpanData] {
        fixture.exporter.spans.filter { span in
            span.name == "app.ui.navigation" && span.attributes["navigation.name"] == .string(screenName)
        }
    }
}


// MARK: - Fixture types

private struct BoundaryFixture {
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

private struct BoundaryHeldRequest {
    let url: URL
    let task: URLSessionDataTask
    let completed: XCTestExpectation
}
