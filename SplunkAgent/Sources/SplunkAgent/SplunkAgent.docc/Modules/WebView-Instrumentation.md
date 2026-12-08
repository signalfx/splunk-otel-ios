# WebView Instrumentation

This module provides a bridge to link native RUM sessions with Browser RUM sessions in `WKWebView`s.

| | |
|---|---|
| **Module** | `SplunkWebView` |
| **Enabled by Default?** | Yes |
| **Public API?** | Yes |

If you use Splunk Browser RUM in your web content, this module allows you to correlate the native session with the browser session, providing a complete end-to-end view of the user's journey.

> Tip: You can access all related API via SplunkRum instance property: ``SplunkRum/webViewNativeBridge``

## Usage

Assuming `agent` is the ``SplunkRum`` instance you retained after installation.

For each `WKWebView` that needs to be instrumented, call the integration method.

```swift
import WebKit

let webView = WKWebView()
// ... configure webView ...
agent?.webViewNativeBridge.integrateWithBrowserRum(webView)
webView.loadHTMLString(contentIncludingEmbeddedBRUMLibrary, baseURL: nil)
```

This injects a JavaScript object (window.SplunkRumNative) that the Browser RUM agent can use to retrieve the native session ID.

Native session updates and replies contain the current session ID, or an empty string and null metadata when there is no session. The synchronous getter returns the cached ID. A newly loaded page initially uses the value from the injected script and asks native for the current value. The SDK pushes subsequent changes to the main frame and calls the page's `onNativeSessionIdChanged` callback if the page set one. Iframes refresh when they ask native.

> Important: For best results, it is recommended you load the web content that includes the Browser RUM library only after making the `integrateWithBrowserRum()` call.

> Important: The Splunk RUM integration modifies the `WKWebViewConfiguration`'s `userContentController`. Avoid replacing the `userContentController` object after calling `integrateWithBrowserRum()`, as this will break the native-to-web bridge.
