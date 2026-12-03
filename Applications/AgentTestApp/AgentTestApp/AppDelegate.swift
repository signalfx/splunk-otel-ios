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
// - APPD_FIRST (default): Initialize AppDynamics before calling SplunkRum.install.
// - APPD_SECOND: Initialize AppDynamics after the SplunkRum.install call.
// - APPD_DISABLED: Run the Splunk baseline. The AppDynamics SDK stays linked but is never initialized here.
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

        let agentConfig = AgentConfiguration(
            endpoint: splunkEndpointFromEnvironment(),
            appName: "AgentTestApp",
            deploymentEnvironment: "dev"
        )
        .enableDebugLogging(true)
        .globalAttributes(
            MutableAttributes(dictionary: [
                "teststring": .string("value"),
                "testint": .int(100)
            ])
        )
        .spanInterceptor { spanData in
            var attributes = spanData.attributes
            attributes["test_attribute"] = AttributeValue("test_value")

            var modifiedSpan = spanData
            modifiedSpan.settingAttributes(attributes)

            return modifiedSpan
        }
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
            // Configuration errors can include the supplied RUM access token.
            print("Unable to start the Splunk agent. Check the local Run scheme and endpoint configuration.")
        }

        #if APPD_SECOND
            startAppDynamicsIfConfigured()
        #endif

        // Navigation Instrumentation
        SplunkRum.shared.navigation.preferences.enableAutomatedTracking = true

        // Start session replay
        SplunkRum.shared.sessionReplay.start()

        // API to update Global Attributes
        SplunkRum.shared.globalAttributes.setBool(true, for: "isWorkingHard")
        SplunkRum.shared.globalAttributes[string: "secret"] = "Red bull"

        return true
    }

    private func splunkEndpointFromEnvironment() -> EndpointConfiguration? {
        // Set both variables in the local Xcode scheme under Run > Arguments > Environment Variables.
        let environment = ProcessInfo.processInfo.environment
        guard
            let realm = environment["SPLUNK_RUM_REALM"], !realm.isEmpty,
            let token = environment["SPLUNK_RUM_ACCESS_TOKEN"], !token.isEmpty
        else {
            print("Splunk endpoint deferred. Set SPLUNK_RUM_REALM and SPLUNK_RUM_ACCESS_TOKEN in the local Xcode Run scheme.")
            return nil
        }

        return EndpointConfiguration(realm: realm, rumAccessToken: token)
    }

    #if APPD_FIRST || APPD_SECOND
        private func startAppDynamicsIfConfigured() {
            guard let appKey = ProcessInfo.processInfo.environment["APPDYNAMICS_EUM_APP_KEY"], !appKey.isEmpty else {
                print("AppDynamics startup skipped. Set APPDYNAMICS_EUM_APP_KEY in the local Xcode Run scheme.")
                return
            }

            let configuration = ADEumAgentConfiguration(appKey: appKey)
            configuration.crashReportingEnabled = false
            ADEumInstrumentation.initWith(configuration)
        }
    #endif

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
