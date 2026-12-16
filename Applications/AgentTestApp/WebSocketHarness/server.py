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

import base64
import gzip
import hashlib
import json
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from queue import Queue

WEBSOCKET_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
SUBPROTOCOL = "agent-test"
SPAN_NAME = "WebSocket connect"
PARENT_SPAN_NAME = "AgentTestApp WebSocket test parent"


class HandshakeServer(ThreadingHTTPServer):
    def __init__(self):
        super().__init__(("127.0.0.1", 0), HandshakeHandler)
        self.events = Queue()

    def report(self, kind, **details):
        self.events.put({"kind": kind, **details})


class HandshakeHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def reply(self, status, body=b""):
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        if body:
            self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        key = self.headers.get("Sec-WebSocket-Key")
        upgrade = self.headers.get("Upgrade", "").lower()
        if self.path not in {"/accept", "/reject"} or upgrade != "websocket" or not key:
            self.reply(404)
            return

        if self.path == "/reject":
            self.reply(403)
            self.server.report("handshake", status=403)
            return

        digest = hashlib.sha1((key + WEBSOCKET_GUID).encode("ascii")).digest()
        self.send_response(101)
        self.send_header("Upgrade", "websocket")
        self.send_header("Connection", "Upgrade")
        self.send_header("Sec-WebSocket-Accept", base64.b64encode(digest).decode("ascii"))
        offered_protocols = self.headers.get("Sec-WebSocket-Protocol", "").split(",")
        if SUBPROTOCOL in (protocol.strip() for protocol in offered_protocols):
            self.send_header("Sec-WebSocket-Protocol", SUBPROTOCOL)
        self.end_headers()
        self.server.report("handshake", status=101)

        # Hold the connection open, then send a normal close frame (code 1000).
        # A correct handshake trace finishes independently of socket closure.
        self.close_connection = True
        time.sleep(12)
        try:
            self.wfile.write(bytes([0x88, 2, 3, 232]))
            self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            pass
        self.server.report("close", time_ns=time.time_ns())

    def do_POST(self):
        if self.path != "/v1/traces":
            self.reply(404)
            return

        try:
            body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
            if self.headers.get("Content-Encoding") == "gzip":
                body = gzip.decompress(body)
            payload = json.loads(body or b"{}")
            spans = list(websocket_spans(payload))
        except (AttributeError, KeyError, OSError, TypeError, ValueError):
            self.server.report("invalid_trace_payload")
            self.reply(400)
            return

        for span in spans:
            self.server.report(**span)
        self.reply(200, b"{}")


def websocket_spans(payload):
    for resource in payload.get("resourceSpans", []):
        for scope in resource.get("scopeSpans", []):
            for span in scope.get("spans", []):
                if span.get("name") == PARENT_SPAN_NAME:
                    yield {"kind": "parent", "trace_id": span["traceId"], "span_id": span["spanId"]}
                    continue
                if span.get("name") != SPAN_NAME:
                    continue

                # Retain only the fields needed to check the outcome, duration, and parent.
                http_status = next(
                    (attr["value"].get("intValue") for attr in span.get("attributes", []) if attr["key"] == "http.response.status_code"),
                    None,
                )
                yield {
                    "kind": "span",
                    "http_status": int(http_status) if http_status is not None else None,
                    "otel_status": span.get("status", {}).get("code", 0),
                    "end_time_ns": int(span["endTimeUnixNano"]),
                    "trace_id": span["traceId"],
                    "parent_span_id": span.get("parentSpanId"),
                }
