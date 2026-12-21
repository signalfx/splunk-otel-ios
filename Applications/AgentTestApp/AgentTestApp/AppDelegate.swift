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

import ADEUMInstrumentation
import OpenTelemetryApi
import SplunkAgent
import SplunkNetwork
import UIKit

// Set APPD_STARTUP_ORDER in the AgentTestApp target's Build Settings, then rebuild.
// - APPD_FIRST: Initialize AppDynamics before calling SplunkRum.install.
// - APPD_SECOND: Initialize AppDynamics after the SplunkRum.install call.
// - APPD_DISABLED (default): Run the Splunk baseline without initializing AppDynamics.
// For either enabled mode, set APPDYNAMICS_EUM_APP_KEY in the local Xcode scheme under Run > Arguments.
#if !APPD_FIRST && !APPD_SECOND && !APPD_DISABLED
    #error("Set APPD_STARTUP_ORDER to APPD_FIRST, APPD_SECOND, or APPD_DISABLED.")
#endif

@main
class AppDelegate: UIResponder, UIApplicationDelegate {

    // MARK: - Application lifecycle

    func application(_: UIApplication, didFinishLaunchingWithOptions _: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        #if APPD_FIRST
            startAppDynamicsIfConfigured()
        #endif

        // Alternative deprecated Builder setup
        //        let builder = SplunkRumBuilder(
        //            realm: "realm",
        //            rumAuth: "token"
        //        )
        //            .setApplicationName("App Name")
        //            .deploymentEnvironment(environment: "dev")
        //            .debug(enabled: true)
        //            .sessionSamplingRatio(samplingRatio: 1)
        //            .showVCInstrumentation(true)
        //            .slowRenderingDetectionEnabled(true)
        //            .slowFrameDetectionThresholdMs(thresholdMs: 400)
        //            .frozenFrameDetectionThresholdMs(thresholdMs: 700)
        //            .globalAttributes(globalAttributes: ["isWorkingHard": true, "secret": "Red bull"])
        //            .ignoreURLs(ignoreURLs: try! NSRegularExpression(pattern: ".*\\.(jpg|jpeg|png|gif)$"))
        //            .networkInstrumentation(enabled: true)
        //            .build()

        let environment = ProcessInfo.processInfo.environment
        let testTraceEndpoint = environment["AGENT_TEST_TRACE_ENDPOINT"].flatMap { URL(string: $0) }
        let isWebSocketCheck = environment["AGENT_TEST_WEBSOCKET_ACCEPT_URL"] != nil || environment["AGENT_TEST_WEBSOCKET_REJECT_URL"] != nil
        let endpointConfig =
            testTraceEndpoint.map { EndpointConfiguration(trace: $0) }
            ?? rumEndpointFromEnvironment(environment)

        let agentConfig = makeAgentConfiguration(endpoint: endpointConfig, isWebSocketCheck: isWebSocketCheck, useLocalCollector: testTraceEndpoint != nil)
        let networkConfig = NetworkInstrumentationConfiguration(
            capturedRequestHeaders: ["Accept", "Content-Type", "X-Request-ID"],
            capturedResponseHeaders: ["Content-Type", "X-Request-ID", "Server"]
        )

        do {
            _ = try SplunkRum.install(
                with: agentConfig,
                moduleConfigurations: [networkConfig]
            )
        }
        catch {
            print("Unable to start the Splunk agent. Check the endpoint in the local Xcode Run scheme.")
        }

        #if APPD_SECOND
            startAppDynamicsIfConfigured()
        #endif

        // Navigation Instrumentation
        SplunkRum.shared.navigation.preferences.enableAutomatedTracking = true

        // Start session replay
        if testTraceEndpoint == nil, !isWebSocketCheck {
            SplunkRum.shared.sessionReplay.start()
        }

        // API to update Global Attributes
        SplunkRum.shared.globalAttributes.setBool(true, for: "isWorkingHard")
        SplunkRum.shared.globalAttributes[string: "secret"] = "Red bull"

        runWebSocketHandshakeChecks(environment: environment)

        return true
    }

    private func makeAgentConfiguration(endpoint: EndpointConfiguration?, isWebSocketCheck: Bool, useLocalCollector: Bool) -> AgentConfiguration {
        AgentConfiguration(
            endpoint: endpoint,
            appName: "AgentTestApp",
            deploymentEnvironment: "dev"
        )
        .enableDebugLogging(!useLocalCollector && !isWebSocketCheck)
        .globalAttributes(
            MutableAttributes(dictionary: [
                "teststring": .string("value"),
                "testint": .int(100)
            ])
        )
        .spanInterceptor { spanData in
            if isWebSocketCheck, spanData.name == "WebSocket connect" {
                let sessionID = spanData.attributes["session.id"]?.description ?? "unavailable"
                let httpStatus = spanData.attributes["http.response.status_code"]?.description ?? "unavailable"
                NSLog("WebSocket check session=%@ span=%@ status=%@", sessionID, spanData.spanId.hexString, httpStatus)
            }

            var attributes = spanData.attributes
            attributes["test_attribute"] = AttributeValue("test_value")

            var modifiedSpan = spanData
            modifiedSpan.settingAttributes(attributes)

            return modifiedSpan
        }
    }

    private func rumEndpointFromEnvironment(_ environment: [String: String]) -> EndpointConfiguration? {
        guard let realm = environment["SPLUNK_RUM_REALM"], !realm.isEmpty,
            let token = environment["SPLUNK_RUM_ACCESS_TOKEN"], !token.isEmpty
        else {
            return nil
        }

        return EndpointConfiguration(realm: realm, rumAccessToken: token)
    }

    /// Set these URLs in the local Xcode Run scheme to exercise the two handshake outcomes.
    private func runWebSocketHandshakeChecks(environment: [String: String]) {
        let acceptURL = environment["AGENT_TEST_WEBSOCKET_ACCEPT_URL"].flatMap { URL(string: $0) }
        let rejectURL = environment["AGENT_TEST_WEBSOCKET_REJECT_URL"].flatMap { URL(string: $0) }
        guard acceptURL != nil || rejectURL != nil else {
            return
        }

        let session = URLSession(configuration: .ephemeral, delegate: WebSocketTestSessionDelegate(), delegateQueue: nil)
        let tracer = OpenTelemetry.instance.tracerProvider.get(instrumentationName: "AgentTestApp")
        let parent = tracer.spanBuilder(spanName: "AgentTestApp WebSocket test parent")
        parent.withActiveSpan { _ in
            if let acceptURL {
                let task = session.webSocketTask(with: acceptURL, protocols: ["agent-test"])
                task.delegate = WebSocketTestTaskDelegate()
                task.resume()
            }

            if let rejectURL {
                let task = session.webSocketTask(with: URLRequest(url: rejectURL))
                task.delegate = WebSocketTestTaskDelegate()
                task.resume()
            }
        }
        session.finishTasksAndInvalidate()
    }

    func application(
        _: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options _: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        // Called when a new scene session is being created.
        // Use this method to select a configuration to create the new scene with.
        UISceneConfiguration(name: "Default Configuration", sessionRole: connectingSceneSession.role)
    }
}

private final class WebSocketTestTaskDelegate: NSObject, URLSessionWebSocketDelegate {
    func urlSession(_: URLSession, webSocketTask _: URLSessionWebSocketTask, didOpenWithProtocol _: String?) {
        NSLog("AgentTestApp WebSocket task delegate received didOpen")
    }

    func urlSession(_: URLSession, task: URLSessionTask, didFinishCollecting _: URLSessionTaskMetrics) {
        if (task.response as? HTTPURLResponse)?.statusCode == 403 {
            NSLog("AgentTestApp WebSocket task delegate received rejection metrics")
        }
    }
}

private final class WebSocketTestSessionDelegate: NSObject, URLSessionWebSocketDelegate {
    func urlSession(_: URLSession, webSocketTask _: URLSessionWebSocketTask, didOpenWithProtocol _: String?) {
        NSLog("AgentTestApp WebSocket session delegate received didOpen")
    }

    func urlSession(_: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if (task.response as? HTTPURLResponse)?.statusCode == 403, error != nil {
            NSLog("AgentTestApp WebSocket session delegate received rejection completion")
        }
    }
}
