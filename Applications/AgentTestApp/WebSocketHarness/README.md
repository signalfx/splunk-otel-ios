# WebSocket handshake prototype check

This harness runs AgentTestApp twice on an iOS simulator. It tests the WebSocket prototype from the current checkout with AppDynamics 2024.12.0 starting first and starting second. It builds a temporary copy of AgentTestApp with the [AppDynamics overlay](AppDynamics.patch), keeping the checked-in Xcode project independent of AppDynamics.

## Run both startup orders

From the repository root, use Xcode, Python 3, Git, and an installed iOS simulator. Find the simulator's UDID and boot it if needed.

```sh
xcrun simctl list devices available
xcrun simctl bootstatus '<simulator-udid>' -b
python3 Applications/AgentTestApp/WebSocketHarness/run.py --device-id '<simulator-udid>'
```

Enter a valid test AppDynamics EUM app key at the hidden prompt, or supply it through the `APPDYNAMICS_EUM_APP_KEY` environment variable. The runner passes the key to the simulator at launch and redacts it from captured app output. Keep credentials in your local environment. The Splunk SDK exports to a loopback OTLP receiver, so the check needs no Splunk RUM realm or token.

The runner builds the `AgentTestApp` scheme once with `APPD_STARTUP_ORDER=APPD_FIRST` and once with `APPD_STARTUP_ORDER=APPD_SECOND`. It launches each build with fresh loopback endpoints. The prototype's test app uses a session delegate and the URL-plus-protocols factory for the accepted handshake, and a `URLRequest` on the shared session for the rejected handshake.

## Expected result

For each startup order, the runner verifies the initialization sequence and exactly two exported `WebSocket connect` spans.

| Handshake | Expected OTLP span |
| --- | --- |
| Successful upgrade to `/accept` | HTTP 101 and status `OK` |
| Rejected upgrade to `/reject` | HTTP 403 and status `ERROR` |

The successful span must end before the server closes the socket, and the app's existing session delegate must receive `didOpen`. The runner prints one JSON result per startup order and exits with an error if either fails. It prints the temporary directory containing build logs, redacted app logs, and the receiver's assertion data. The receiver saves only handshake status, span status, and timing fields.

For an iOS 15 result, select a runnable iOS 15 simulator on a compatible macOS/Xcode host. Both orders have been demonstrated on iOS 17.0.1 and 18.6. iOS 15 runtime verification is still open.
