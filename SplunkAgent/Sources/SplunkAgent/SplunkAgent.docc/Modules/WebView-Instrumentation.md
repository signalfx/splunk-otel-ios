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

The bridge reports the ID of the agent's current session, and an empty string while the agent has no session. When the agent's session changes, the agent pushes the new session ID into the bridge in the main frame of every instrumented web view, so the bridge reports the new ID at once, and calls the page's `onNativeSessionIdChanged` callback, if the page set one. Browser RUM picks up the new ID the next time it reads the bridge. A page that loads later asks the app for the current session when its bridge is set up. An iframe's bridge gets the new ID when it next asks the app.

> Important: For best results, it is recommended you load the web content that includes the Browser RUM library only after making the `integrateWithBrowserRum()` call.

> Important: The Splunk RUM integration modifies the `WKWebViewConfiguration`'s `userContentController`. Avoid replacing the `userContentController` object after calling `integrateWithBrowserRum()`, as this will break the native-to-web bridge.
