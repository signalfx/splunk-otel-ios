# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

* Added `Session.previousSessionIdUserInfoKey`, the `userInfo` key under which `Session.sessionDidResetNotification` carries the previous session ID. DEMRUM-7202

### Changed

* Calling `integrateWithBrowserRum(_:)` again on an instrumented web view now gives the open page the current session. The SDK does not change the web view's user scripts. DEMRUM-6858
* The SDK now registers the bridge's script message handler (`SplunkRumNativeUpdate`) once per content controller. If the app removes that handler after calling `integrateWithBrowserRum(_:)`, a later call no longer adds it back, and the page cannot ask the app for the session. DEMRUM-6858
* When the agent's session changes, it pushes the new session ID into the bridge in the main frame of every instrumented web view, so the bridge reports the new ID at once. Before, the bridge kept the previous ID until it next asked the app. DEMRUM-6858
* Spans whose `session.id` is missing, or is not 32 lowercase hexadecimal characters, are dropped before they are stored (breaking change). A dropped span does not release a held `session.start`. Custom events and errors are sent as spans, so this applies to them too. With debug logging on, the agent logs how many spans each export batch dropped. DEMRUM-6856
* The session check runs before the `spanInterceptor`, so the interceptor no longer sees spans that will be dropped. DEMRUM-6856
* A span is dropped if the `spanInterceptor` changes or removes its `session.id`, or adds, changes or removes its `session.previous_id`; with debug logging on, the agent logs how many spans each export batch dropped for this. Such a span releases no held `session.start`. A global attribute named `session.id` or `session.previous_id` is ignored on every span, so it cannot give a span a session when the agent has none (breaking change). DEMRUM-7201
* A custom event or error takes the session that is current when it is published, not the session found for its timestamp. After the device clock is set back, it is no longer attributed to an ended session. Session Replay data and crash reports still use the session found for their timestamp. DEMRUM-7201
* `session.id` and `session.previous_id` are set only by the agent on custom events, errors, workflow spans and screen spans. A value passed in the attributes of `trackCustomEvent`, `trackError`, `trackException` or `track(screen:attributes:)`, returned in the attributes of a `NavigationEventProcessor` event, or set on the span that `trackWorkflow` returns, is ignored. The span that `trackWorkflow` returns is no longer an OpenTelemetry SDK span type: casting it with `as?` to one such as `ReadableSpan` returns `nil`, and `as!` crashes (breaking change). DEMRUM-7201
* `Session.sessionDidResetNotification` is now also posted for the first session of each process (breaking change). An observer registered before you install the agent receives it as its first did-reset notification; observers registered later miss it. It is posted after `SplunkRum.install` has set `SplunkRum.shared`, before `install` returns on the main thread, or later on the main queue when `install` is called off the main thread. After a rotation at the maximum session length, `userInfo` carries the previous session ID under `Session.previousSessionIdUserInfoKey` (`"previousSessionId"`), the value that the new `session.start` event carries in `session.previous_id` when it is sent. The first session and a rotation after the background timeout have no `userInfo`, so a missing `userInfo` does not mean that a process started. The notification is always posted on the main thread, in the order of the changes. DEMRUM-7202
* The session ID is now optional because the agent can have no session (breaking change). `SessionState.id` is `String?`, and `SessionState.start` and `lastActivity` are `Int64?`. In Objective-C, `SPLKSessionState.sessionID` is `nullable`, and `start` and `lastActivity` return 0 when there is no session. `SplunkRum.getSessionId()` returns `String?`. Each optional value is `nil` before installation and when the agent is sampled out; in these two cases earlier versions returned the text `no-op` as the session ID. With `allowBackgroundSessionCreation` set to `false`, each is also `nil` before the app first becomes active and after a session ends. `Session.metadata` also returns `nil` in these states. Check the value before you use it, for example `if let sessionId = SplunkRum.shared.session.state.id { ... }`. Warning: in Objective-C, a `nil` session ID in a collection literal such as `@{@"rumSessionId": state.sessionID}` raises `NSInvalidArgumentException`; check it first, for example `NSString *sessionID = state.sessionID; if (sessionID != nil) { ... }`.
* `Session.sessionId(for:)` returns `nil` for timestamps after a session's recorded end. The session current at termination still covers later timestamps until the process exits.
* A repeated `didEnterBackgroundNotification` no longer restarts the background timeout.
* Session Replay starts a new data chunk when the session changes. The agent sends recording data only for times when it has a session. While a session exists, `start()` and `stop()` still start and stop recording on the calling thread, before they return.
* A crash report that holds no stored session ID is dropped, and a debug log line records each drop (breaking change). This covers a crash during installation before the crash reporter first stores the session ID (after an installation off the main thread, until the main queue next runs), and a pending report from an earlier SDK version that stored no session ID.

### Fixed

* HTTP spans no longer emit a negative response body size when the response length is unknown.
* A page in an instrumented web view now asks the app for the current session as soon as it loads, and again when it returns from the back-forward cache. Before, a page that loaded after a session change used the session of the first `integrateWithBrowserRum(_:)` call for up to 5 seconds. DEMRUM-6858
* Calling `integrateWithBrowserRum(_:)` again on the same web view no longer removes and re-adds the bridge's message handler, so a session request from the page can no longer fail during the call. DEMRUM-6858
* Session Replay data that starts at a time no session covers is now deleted from the device. Previously, it stayed on the device: the Session Replay module processed it again at every launch, but the agent never sent it. In a launch where the agent could not read its stored sessions (for example, before the first unlock after a restart), it does not delete such data; a later launch decides with the sessions it reads then. DEMRUM-7274
* Session Replay data that starts in the same millisecond as a new session is now sent under that session. Previously, the start was cut to whole milliseconds and fell just before the session, so the data matched the previous session or none. DEMRUM-7274
* A session that the agent creates during a background launch now gets the background timeout: if the app is opened more than 15 minutes after a background launch, a new session starts. Before, the session could continue into a foreground use hours later. This applies when the agent is installed in `application(_:didFinishLaunchingWithOptions:)`, in a SwiftUI `App.init`, or off the main thread; after an installation on the main thread, a new session also starts when the app keeps running in the background that long. DEMRUM-7275
* A crash report that holds no session ID is no longer attributed to the session of the launch that reports it.
* A crash shortly after a session started, rotated or ended no longer carries the previous session ID, or none, for up to 5 seconds. The crash reporter now updates its stored session ID during every session change.
* Session rotation at the maximum session length (4 hours by default) and expiry after the background timeout (15 minutes by default) now run when the agent is installed off the main thread, for example by React Native. The 1-second refresh timer, which depended on the installing thread's run loop, is replaced by a call scheduled on the main queue for the next session limit. Session reset notifications for these limits are posted on the main thread.
* A session limit that passes just before the app terminates no longer rotates or ends the session during termination, and no reset notification is posted then.

## [2.6.0] - 2026-11-19

### Added

* Added Swift and Objective-C runtime controls under `sessionReplay.preferences.interactionCapture` for enabling or disabling keyboard, touch, gesture, focus, and rage tap interactions in Session Replay.

### Changed

* Reduced disk reads and memory use when detecting the payload format of recovered uploads by reading only the first byte instead of loading and parsing the entire file.
* Renamed the span that reports the agent installation from `SplunkRum.initialize` to `SplunkRum.install`, to match the `SplunkRum.install(with:moduleConfigurations:)` method and the Android agent 2.4.0 and later. The span keeps its parent, attributes and events. Apps on earlier agent versions still send `SplunkRum.initialize`, so dashboards, detectors and queries that filter on the span name must match both names. A `spanInterceptor` that matches this span by name must use the new name. DEMRUM-7220

### Fixed

* Fixed the default Session Replay sampling rate after agent installation. When no sampling rate is configured, the effective rate is now 0.2 (20%) as intended.
* A session that produces no telemetry no longer shows up as an empty session with zero duration. The `session.start` event is now sent with the session's first exported telemetry instead of when the session is created. Spans dropped by a `spanInterceptor` do not count as exported telemetry.
* Fixed a data race when several threads read the anonymous user ID for the first time at the same moment. The race could crash the app soon after the agent was installed. On the first launch of an app, it could also give some early signals a `user.anonymous_id` that differs from the stored one.
* WebView instrumentation now skips bridge injection instead of crashing if the JavaScript bridge resource is missing or unreadable.

## [2.5.0] - 2026-11-05

### Added

* Session Replay now captures text content in wireframes for SwiftUI applications.

### Changed

* Updated Cisco Session Replay binaries to 2.0.0.300.
* The XCFramework release pipeline now includes all 14 Cisco Session Replay modules and an SDK size report for the five added modules. All frameworks are dynamic by default; Cisco Session Replay frameworks can be built as static archives with `CISCO_MACH_O_TYPE=staticlib`.

## [2.4.3] - 2026-10-14

### Changed

* Raised the minimum supported iOS and iPadOS version from 13 to 15. Applications targeting iOS or iPadOS 13 and 14 are no longer supported.
* Replaced the external PLCrashReporter package dependency with the SDK-owned, symbol-prefixed `SplunkCrashReporter` implementation.
* Network span start times now use the `http.request.started` timestamp recorded when the task is resumed.
* Network spans for requests that are never resumed are suppressed.
* Downloads and uploads use a 30-minute telemetry watchdog; ordinary requests use a 5-minute watchdog without cancelling the application task.

### Fixed

* Fixed network spans remaining open when URLSession does not deliver a terminal callback by ending them at the instrumentation deadline.

### Fixed

* Fixed AppStart classification for delayed and background-launched hybrid applications. AppStart now uses the captured `didBecomeActive` timestamp, requires a one-shot lifecycle snapshot with explicit launch and activation provenance for ambiguous late handoffs, excludes background residence from warm-start duration, and suppresses any resolved cold, warm, or hot span longer than ten seconds. The legacy timestamp-only hybrid handoff is deprecated. DEMRUM-6128


## [2.4.2] - 2026-09-09

### Changed

* Set the periodic in-memory trace batch drain interval to 1 second.
* Added the optional `app.previous_version` resource attribute, which identifies the app version installed immediately before the current version.
* Updated Cisco Session Replay binaries to 1.1.3.266

### Added

* Added `skills/splunk-rum-ios/` — a skill bundle for coding agents instrumenting customer iOS apps with Splunk RUM. Covers install, endpoint setup, navigation, network, Session Replay, Objective-C, dSYM, and verification workflows.

### Fixed

* Fixed Server-Timing `traceparent` parsing to support bitmask trace flags, including the W3C random trace ID flag.
* Fixed Server-Timing `traceparent` parsing to reject all-zero trace IDs and span IDs, which are invalid according to the OpenTelemetry trace context requirements.
* Fixed URLSession network span finalization races that could drop Server-Timing links and response attributes, duplicate attribute processing, or end spans on nonterminal task states.
* Fixed a crash during `NavigationSplitView` multiwindow resizing on iPad when automated navigation tracking is enabled. Fixes issue #711.

## [2.4.1] - 2026-08-13

### Changed

* Deployment environment resources now use the OpenTelemetry `deployment.environment.name` attribute instead of `deployment.environment`

### Added

* Session Replay segment metadata now includes a `userActivity` field containing Unix-millisecond timestamps of user interactions that occurred during the segment window, enabling timeline visualization in the backend. Timestamps are only collected while Session Replay is recording; disabling `InteractionsConfiguration` does not affect Session Replay segment recording but does prevent user-activity timestamps from being collected because they originate from the Interactions detector. #646
* Added `customTracking.trackError(typeName:message:stacktrace:attributes:)` for reporting an error with an explicitly supplied stacktrace. Unlike the existing `trackError` overloads, the supplied stack is emitted verbatim as `exception.stacktrace` (no native stack is derived) and the resulting `component=error` span is named after `typeName` (falling back to `"error"`). This is the native emission path for caught JavaScript/Dart errors bridged from the React Native and Flutter agents. A matching Objective-C selector (`trackErrorWithType:message:stacktrace:attributes:`) is also available.

### Fixed

* Improved accuracy of `slowRenders` and `frozenRenders` detection: the detector now derives the expected cadence per frame, counts a continuous freeze once, and makes slow and frozen classifications mutually exclusive. #696
* Fixed a spurious `frozenRenders` event that could be emitted when the app backgrounded while a frame was in flight. #696

## [2.4.0] - 2026-07-20

### Fixed

* Fixed non-finite floating-point span attributes blocking subsequent trace export from the in-memory batch queue.

### Changed

* Trace spans are now persisted in batches of up to 100 every 0.5 seconds, reducing disk activity and export overhead. Spans still buffered in memory may be lost if the app crashes or is force-terminated.

## [2.3.2] - 2026-07-09

### Added

* Custom error and exception reporting now includes crash-report-style metadata: `crash.processPath`, `exception.images`, and `exception.threads` stack frames with resolved binary image names. Configure via `CustomTrackingConfiguration.includeBinaryImagesOnErrors` (Swift) or `SPLKCustomTrackingConfiguration.includeBinaryImagesOnErrors` (Objective-C). #677

### Changed

* OTLP exporter `User-Agent` headers now identify the Splunk RUM agent version, OS name/version, and OTLP exporter package version. #682

### Fixed

* Fixed SDK-owned exporter uploads incorrectly being emitted as Network Instrumentation HTTP spans. Internal SDK requests are now excluded from network telemetry. #683

## [2.3.1] - 2026-06-15

### Fixed

* Fixed `ShowVC` and `PresentationTransition` timing spans incorrectly emitting `last.screen.name` with the destination screen name instead of the actual previous screen name. #662
* Fixed automated screen tracking incorrectly firing for internal UIKit controllers `UIEditingOverlayViewController` and `UITrackingElementWindowController`. #667
* Fixed `app.ui.navigation` spans incorrectly emitting `last.screen.name` with the value `"unknown"` on the first navigation event. The attribute is now omitted when no previous screen has been shown. #661
* Fixed the SwiftUI View modifier `sessionReplaySensitive` API ambiguity. #676

### Changed

* HTTP client spans now emit the OpenTelemetry `network.protocol.version` attribute instead of the deprecated `http.protocol.version` key. The attribute is omitted when the negotiated protocol version cannot be determined from response headers. #656

## [2.3.0] - 2026-05-18

### Added

* Added automated screen tracking for `UIViewController` transitions #590
* Added automated screen tracking for `UINavigationController` push/pop (including interactive pop cancellation) #587
* Added automated screen tracking for modal presentation/dismissal. #599
* Added manual screen name tracking via `track(screen:attributes:)` and the `.trackScreen` SwiftUI view modifier, with optional custom attributes. Manual calls bypass the `NavigationEventProcessor` and always emit spans. #621
* Added `NavigationEventProcessor` protocol (in `SplunkNavigation`; requires `import SplunkNavigation`) for custom screen name transforms, event filtering, and span attributes on navigation events. #624
* Added `navigation.name` attribute on `app.ui.navigation` screen-change spans. #625
* Added navigation module integration in `SplunkAgent` proxy with Swift and Objective-C API surfaces. #618

### Changed

* Navigation spans now use the span name `app.ui.navigation` (previously `screen name change`). #625

### Fixed

* Fixed xcframework build system. #647

## [2.2.3] - 2026-05-12

### Fixed

* Fixed nested frameworks in the CiscoSessionReplay.framework. Fixes #633. #654

## [2.2.2] - 2026-04-15

### Added

* Added public references to sessionWillResetNotification and sessionDidResetNotification. #614
* Added optional support to capture network headers. #604
* Session Replay now captures text content in wireframes for UIKit applications. #615

### Changed

* Updated endpoint from signalfx.com to observability.splunkcloud.com. #612

## [2.2.1] - 2026-03-19

### Added

* Added session metadata property (`Session.metadata`). #602
* Added session start timestamp (`SessionState.start`) and last activity timestamp (`SessionState.lastActivity`) to the public API. #602
* Added W3C trace context header injection for instrumented `URLSession` requests. #574
* Added `NetworkInstrumentationConfiguration.injectTraceHeaders` to allow disabling trace header injection. #574

## [2.2.0] - 2026-03-11

### Added

* Added support for the setting of endpointConfiguration to be deferred until after agent initialization. Disabling the endpoint is also supported with caching of pending spans. #457
* Added support for adjusting the Session Replay sampling rate. #575

### Changed

* The SDK now uses static binary dependencies to enhance integration in complex deployment scenarios. #593

## [2.1.0] - 2026-02-23

### Added

* XCFramework build system for binary distribution of the SDK. #568

### Changed

* Replaced OTLP binary protobuf with custom JSON encoding to reduce binary size. The SDK now uses `opentelemetry-swift-core` (API/SDK only) instead of the full `opentelemetry-swift` package with protocol exporters. #566

## [2.0.7] - 2026-02-04

### Fixed

* Fixed a SpanData race condition deallocation crash. Fixes #550. #562

## [2.0.6] - 2026-02-02

### Changed

* Updated Network Monitor to remove crashes during network radio change notifications.
* Updated and unpinned the opentelemetry-swift dependency to latest version, using the new split repos (opentelemetry-swift and opentelemetry-swift-core).
* Improved slow‑frame detection accuracy on variable refresh‑rate (ProMotion) displays.

### Fixed

* Updated Network Monitor to remove potential race condition.

## [2.0.5] - 2026-01-19

### Fixed

* Moved auth query parameter value for trace/log/replay exporters into X-SF-Token header.
* 'deploymentEnvironment', in configuration, must now contain a non-empty string.
* Fixed long cold app starts.

## [2.0.4] - 2025-12-01

### Added

* Added runtime support for iOS/iPadOS 13 and above.

### Fixed

* Fixed App Start event in case of a delayed agent install.
* Changed ios.state to ios.app.state in crash spans.

## [2.0.3]

### Added

* Added CFBundleVersion to Resources for inclusion in all spans via app.build_id. #494
* Extended the WKWebView BRUM session ID bridging facility down to iOS 13+. BRUM still only uses the initial sync on iOS 13, but iOS 14+ now exposes the async refresh path previously limited to iOS 15+ should BRUM opt in.

### Changed

* Updated the Network instrumentation to to use the network instrumentation style of 0.13. #490

## [2.0.2]

### Added

* Added compilation support for iOS 13 and 14. On these versions, the main agent remains inactive but will continue to handle pending crash reports. Full instrumentation features are available on iOS 15 and above. #466
* Add the app.installation.id attribute to all signals to uniquely identify each application installation. #452
* Added the session start event. #465 #475
* Added the session replay refresh event. #463

### Fixed

* Fixed SwiftLint and SwiftFormat plugins appearing when importing the agent #454
* Fixed occasional stalled url requests #448

## [2.0.1]

### Added

* Added missing ObjC APIs

### Fixed

* Fixed a bug in the ViewController transition navigation tracking
* Fixed SwiftUI UI element names in automatic navigation tracking

## [2.0.0]

This is a first major stable release of the new Splunk OpenTelemetry Agent.

### Added

* Added compile support for visionOS, tvOS, macOS Catalyst.
* Added Objective-C API.
* Added dSYM upload script.
* Implemented AppState module monitoring application state.

### Changed

* Updated DocC documentation.

### Fixed

* Various bugs.

## [2.0.0-alpha.1]

### Added

* Re-architected the SDK to be a modular Swift Package.
* Added Session Replay integration.
* Added Crash Report Symbolication integration.
* Added new Interaction Tracking feature to automatically capture user taps.
* Added `spanInterceptor` functionality for modifying or dropping spans.

### Changed

* The project is now distributed as a Swift Package named `SplunkAgent`.
* Dependency management now uses Swift Package Manager, replacing in-source dependencies and CocoaPods support.
* The agent now uses OTLP (HTTP/protobuf) for exporting signals. Zipkin support has been removed.

### Deprecated

* The legacy **`SplunkRumBuilder`** class and all of its methods are now deprecated. Users should migrate to using the `AgentConfiguration` struct and the `SplunkRum.install(with:)` method for initialization. The deprecated builder methods include:
    * `init(beaconUrl:rumAuth:)`
    * `init(realm:rumAuth:)`
    * `debug(enabled:)`
    * `deploymentEnvironment(environment:)`
    * `sessionSamplingRatio(samplingRatio:)`
    * `setApplicationName(_:)`
    * `enableDiskCache(enabled:)`
    * `globalAttributes(globalAttributes:)`
    * `showVCInstrumentation(_:)`
    * `screenNameSpans(enabled:)`
    * `slowRenderingDetectionEnabled(_:)`
    * `slowFrameDetectionThresholdMs(thresholdMs:)`
    * `frozenFrameDetectionThresholdMs(thresholdMs:)`
    * `networkInstrumentation(_:)`
    * `ignoreURLs(_:)`
    * `build()`
* Legacy **static functions** on the `SplunkRum` class are deprecated. Users should now access functionality through the singleton `SplunkRum.shared` instance. The deprecated static functions include:
    * `reportError(string:)`
    * `reportError(error:)`
    * `reportError(exception:)`
    * `reportEvent(name:attributes:)`
    * `integrateWithBrowserRum(_:)`
    * `setScreenName(_:)`
    * `addScreenNameChangeCallback(_:)`
    * `getSessionId()`
    * `isInitialized()`
    * `setGlobalAttributes(_:)`
    * `removeGlobalAttribute(_:)`
    * `debugLog(_:)`

### Removed

* The following legacy APIs have been removed and have no direct equivalent in the new architecture:
    * `setLocation(latitude: Double, longitude: Double)`
    * `spanDiskCacheMaxSize(size: Int64)`
    * `setSpanSchedulingDelay(seconds: TimeInterval)`
    * `allowInsecureBeacon(enabled: Bool)`

## [0.11.3](https://github.com/signalfx/splunk-otel-ios/releases/tag/0.11.3)

### Added

* Add option to toggle showVCInstrumentation [#179](https://github.com/signalfx/splunk-otel-ios/pull/179)

### Fixed

* Use session ID for source of randomness when making sampling decisions [#185](https://github.com/signalfx/splunk-otel-ios/pull/185)

## [0.11.2](https://github.com/signalfx/splunk-otel-ios/releases/tag/0.11.2)

### Added

* Implement Sampler protocol for SessionBasedSampler

### Fixed

* Fixes adding a link to a network span if traceparent is not the first key in the string

## [0.11.1](https://github.com/signalfx/splunk-otel-ios/releases/tag/0.11.1)

### Added

* Adds option for slowRenderingDetectionEnabled
* Adds option for bspScheduleDelay

## [0.11.0](https://github.com/signalfx/splunk-otel-ios/releases/tag/0.11.0)

### Added

* Adds reportEvent convenience function.
* Adds ability to import project through cocoapods.

### Deprecated

* Deprecates the use of SplunkRum.initialize. Use the SplunkRumBuilder going forward.
