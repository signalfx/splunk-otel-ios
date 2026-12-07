# Copyright 2026 Splunk Inc.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

import argparse
import getpass
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from collections import Counter
from pathlib import Path
from queue import Empty
from threading import Thread

sys.dont_write_bytecode = True
from server import HandshakeServer

HERE = Path(__file__).resolve().parent
APP = HERE.parent
REPO = APP.parents[1]
BUNDLE_ID = "com.splunk.rum.AgentTestApp.WebSocketHarness"
APP_KEY = "APPDYNAMICS_EUM_APP_KEY"
MARKERS = {
    "APPD_FIRST": ["AppDynamics init returned", "Splunk install returned"],
    "APPD_SECOND": ["Splunk install returned", "AppDynamics init returned"],
}
# OpenTelemetry status codes 1 and 2 represent OK and ERROR.
EXPECTED_SPANS = [(101, 1), (403, 2)]


def simulator_runtime(device_id):
    devices = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devices", "booted", "--json"]))["devices"]
    for runtime, entries in devices.items():
        if runtime.startswith("com.apple.CoreSimulator.SimRuntime.iOS-"):
            for device in entries:
                if device["udid"].upper() == device_id.upper():
                    return runtime
    raise ValueError("Choose a booted iOS simulator from xcrun simctl list devices booted.")


def prepare_app(output):
    app = output / "AgentTestApp"
    shutil.copytree(APP, app, ignore=shutil.ignore_patterns(HERE.name, "xcuserdata", "Package.resolved"))
    subprocess.run(["git", "apply", str(HERE / "AppDynamics.patch")], cwd=app, check=True)

    project = app / "AgentTestApp.xcodeproj/project.pbxproj"
    text = project.read_text()
    reference = 'relativePath = "../../../splunk-otel-ios";'
    if text.count(reference) != 1:
        raise ValueError("The local Splunk package reference changed. Update the harness patch.")
    relative_repo = json.dumps(os.path.relpath(REPO, app))
    project.write_text(text.replace(reference, f"relativePath = {relative_repo};"))
    return project.parent


def build_app(project, device_id, order, derived_data, log, environment):
    command = [
        "xcodebuild", "-project", str(project), "-scheme", "AgentTestApp",
        "-destination", f"id={device_id}", "-derivedDataPath", str(derived_data),
        f"APPD_STARTUP_ORDER={order}", f"PRODUCT_BUNDLE_IDENTIFIER={BUNDLE_ID}", "build",
    ]
    print(f"Building {order} ({log})", flush=True)
    with log.open("w") as output:
        subprocess.run(command, check=True, stdout=output, stderr=subprocess.STDOUT, env=environment)
    return derived_data / "Build/Products/Debug-iphonesimulator/AgentTestApp.app"


def collect_events(server, launch, timeout):
    events = []
    deadline = time.monotonic() + timeout
    settle_until = None
    while time.monotonic() < deadline:
        if settle_until is not None and time.monotonic() >= settle_until:
            break
        if launch.poll() is not None and server.events.empty():
            break
        try:
            events.append(server.events.get(timeout=0.2))
        except Empty:
            continue
        if settle_until is None:
            counts = Counter(event["kind"] for event in events)
            if counts["close"] and counts["parent"] and counts["span"] >= 2:
                settle_until = time.monotonic() + 2
    return events


def run_app(app, device_id, app_key, environment, log, timeout):
    simctl = ["xcrun", "simctl"]
    subprocess.run([*simctl, "install", device_id, str(app)], check=True, timeout=90, env=environment)

    with HandshakeServer() as server, log.open("w") as output:
        server_thread = Thread(target=server.serve_forever, daemon=True)
        server_thread.start()
        port = server.server_port
        launch_environment = {
            **environment,
            f"SIMCTL_CHILD_{APP_KEY}": app_key,
            "SIMCTL_CHILD_AGENT_TEST_TRACE_ENDPOINT": f"http://localhost:{port}/v1/traces",
            "SIMCTL_CHILD_AGENT_TEST_WEBSOCKET_ACCEPT_URL": f"ws://localhost:{port}/accept",
            "SIMCTL_CHILD_AGENT_TEST_WEBSOCKET_REJECT_URL": f"ws://localhost:{port}/reject",
        }

        try:
            with subprocess.Popen(
                [*simctl, "launch", "--terminate-running-process", "--console", device_id, BUNDLE_ID],
                env=launch_environment,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                errors="replace",
            ) as launch:

                def save_console():
                    for line in launch.stdout:
                        output.write(line.replace(app_key, "[redacted]"))

                console = Thread(target=save_console)
                console.start()
                try:
                    return collect_events(server, launch, timeout)
                finally:
                    subprocess.run(
                        [*simctl, "terminate", device_id, BUNDLE_ID],
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                        env=environment,
                    )
                    if launch.poll() is None:
                        launch.terminate()
                    console.join()
        finally:
            server.shutdown()
            server_thread.join()


def verify(order, events, console):
    startup = re.findall(r"WebSocket matrix (AppDynamics init returned|Splunk install returned|AppDynamics app key missing)", console)
    handshakes = [event["status"] for event in events if event["kind"] == "handshake"]
    exported = [event for event in events if event["kind"] == "span"]
    spans = [(event["http_status"], event["otel_status"]) for event in exported]
    parents = [event for event in events if event["kind"] == "parent"]
    linked_to_parent = len(parents) == 1 and len(exported) == 2 and all(
        (event["trace_id"], event["parent_span_id"]) == (parents[0]["trace_id"], parents[0]["span_id"]) for event in exported
    )
    close_time = next((event["time_ns"] for event in events if event["kind"] == "close"), None)
    open_end_time = next(
        (event["end_time_ns"] for event in exported if event["http_status"] == 101),
        None,
    )
    ended_before_close = open_end_time is not None and close_time is not None and open_end_time < close_time
    task_delegate_open = console.count("AgentTestApp WebSocket task delegate received didOpen") == 1
    session_delegate_open = "AgentTestApp WebSocket session delegate received didOpen" in console
    task_delegate_metrics = console.count("AgentTestApp WebSocket task delegate received rejection metrics") == 1
    session_delegate_completion = console.count("AgentTestApp WebSocket session delegate received rejection completion") == 1
    passed = (
        startup == MARKERS[order]
        and sorted(handshakes) == [101, 403]
        and Counter(spans) == Counter(EXPECTED_SPANS)
        and ended_before_close
        and linked_to_parent
        and task_delegate_open
        and not session_delegate_open
        and task_delegate_metrics
        and session_delegate_completion
    )
    return {
        "startup": startup,
        "handshakes": handshakes,
        "spans": spans,
        "successful_span_ended_before_close": ended_before_close,
        "spans_linked_to_test_parent": linked_to_parent,
        "task_delegate_received_did_open": task_delegate_open,
        "session_delegate_received_did_open": session_delegate_open,
        "task_delegate_received_rejection_metrics": task_delegate_metrics,
        "session_delegate_received_rejection_completion": session_delegate_completion,
        "passed": passed,
    }


def main():
    parser = argparse.ArgumentParser(description="Verify both AppDynamics startup orders and WebSocket handshake spans in AgentTestApp.")
    parser.add_argument("--device-id", required=True, help="UDID of a booted iOS simulator")
    parser.add_argument("--derived-data-path", type=Path, help="Reuse an Xcode DerivedData directory")
    parser.add_argument("--timeout", type=int, default=90, help="Maximum seconds to wait for each run (default: 90)")
    args = parser.parse_args()
    if args.timeout <= 0:
        parser.error("--timeout must be positive")

    try:
        runtime = simulator_runtime(args.device_id)
        app_key = (os.environ.get(APP_KEY) or getpass.getpass("AppDynamics EUM app key: ")).strip()
        if not app_key:
            raise ValueError("An AppDynamics EUM app key is required for the startup-order check.")
        environment = {key: value for key, value in os.environ.items() if key != APP_KEY and not key.startswith("SIMCTL_CHILD_")}
        output = Path(tempfile.mkdtemp(prefix="agenttestapp-websocket-"))
        print(f"Simulator runtime: {runtime}. Logs: {output}", flush=True)
        project = prepare_app(output)
        derived_data = args.derived_data_path.resolve() if args.derived_data_path else output / "DerivedData"

        results = []
        for order in MARKERS:
            app = build_app(project, args.device_id, order, derived_data, output / f"{order}-build.log", environment)
            console = output / f"{order}-app.log"
            events = run_app(app, args.device_id, app_key, environment, console, args.timeout)
            (output / f"{order}-server.json").write_text(json.dumps(events, indent=2) + "\n")
            result = {"order": order, **verify(order, events, console.read_text())}
            results.append(result)
            print(json.dumps(result), flush=True)

        return 0 if all(result["passed"] for result in results) else 1
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        print(f"WebSocket harness failed: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
