#!/usr/bin/env python3
"""Loopback HTTP provider for adapter, streaming and cancellation tests."""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import sys
import time

DIRECTORY = Path(sys.argv[1])
UPSTREAM_KEY = "fixture-secret-upstream-0001"


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, _format, *_args):
        return

    def send_json(self, status, value, headers=None):
        data = json.dumps(value, separators=(",", ":")).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Connection", "close")
        for field, value in (headers or {}).items():
            self.send_header(field, value)
        self.end_headers()
        self.wfile.write(data)
        self.close_connection = True

    def do_GET(self):
        if self.path != "/v1/models":
            self.send_json(404, {"error": "fixture missing route"})
            return
        self.send_json(200, {"data": [{"id": "fixture-model"}]})

    def do_POST(self):
        payload = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path not in {"/v1/responses", "/v1/chat/completions", "/v1/messages", "/v1/messages?beta=true",
                             "/v1beta/models/fixture-model:generateContent"}:
            self.send_json(404, {"error": "fixture missing route"})
            return
        if self.path == "/v1/responses":
            if self.headers.get("Authorization") != "Bearer " + UPSTREAM_KEY:
                self.send_json(401, {"error": "unexpected provider key"})
                return
            if payload["model"] != "fixture-model":
                self.send_json(400, {"error": "alias not resolved"})
                return
        if self.path.startswith("/v1/messages"):
            version = "2024-01-01" if self.path.endswith("?beta=true") else "2023-06-01"
            if self.headers.get("x-api-key") != UPSTREAM_KEY or self.headers.get("anthropic-version") != version:
                self.send_json(401, {"type": "error", "error": {"message": "unexpected Anthropic credential"}})
                return
            if self.path.endswith("?beta=true") and self.headers.get("anthropic-beta") != "tools-2024-04-04, fixture-beta":
                self.send_json(400, {"type": "error", "error": {"message": "unexpected Anthropic beta selection"}})
                return
            self.send_json(200, {
                "type": "message", "model": payload["model"], "content": [{"type": "text", "text": "native Anthropic"}],
                "usage": {"input_tokens": 2, "output_tokens": 4}
            })
            return
        if self.path.startswith("/v1beta/models/"):
            if self.headers.get("x-goog-api-key") != UPSTREAM_KEY or "model" in payload:
                self.send_json(401, {"error": {"message": "unexpected Gemini credential or payload"}})
                return
            self.send_json(200, {
                "candidates": [{"content": {"parts": [{"text": "native Gemini"}]}}],
                "usageMetadata": {"promptTokenCount": 3, "candidatesTokenCount": 8}
            })
            return
        request = payload.get("input")
        if request == "retry":
            self.send_json(429, {"message": "keep upstream text private: " + UPSTREAM_KEY}, {"Retry-After": "9"})
            return
        if request == "redirect":
            self.send_json(302, {"error": UPSTREAM_KEY}, {"Location": "http://127.0.0.1:1"})
            return
        if payload.get("stream"):
            self.stream(request)
            return
        self.send_json(200, {
            "id": "resp_fixture_scope", "object": "response", "status": "completed",
            "model": payload.get("model", "fixture-model"),
            "usage": {"input_tokens": 7, "output_tokens": 3},
            "previous_response_id": payload.get("previous_response_id")
        }, {"X-RateLimit-Limit-Requests": "25"})

    def stream(self, request):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Connection", "close")
        self.send_header("X-RateLimit-Limit-Tokens", "2000")
        self.end_headers()
        self.close_connection = True
        if request == "cancel":
            try:
                for _ in range(250):
                    self.wfile.write(b'data: {"type":"fixture.progress"}\n\n')
                    self.wfile.flush()
                    (DIRECTORY / "started").touch()
                    time.sleep(0.035)
            except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError):
                (DIRECTORY / "cancelled").touch()
            return
        event = json.dumps({"type": "response.output_item.added", "item": {
            "type": "function_call", "name": "fixture_tool", "arguments": "{}"
        }})
        self.wfile.write(("data: " + event + "\n\n").encode())
        self.wfile.write(b'data: {"type":"fixture.redaction","value":"fixture-secret-')
        self.wfile.flush()
        time.sleep(0.07)
        self.wfile.write(b'upstream-0001"}\n\n')
        finished = json.dumps({"type": "response.completed", "response": {
            "id": "resp_fixture_scope", "usage": {"input_tokens": 17, "output_tokens": 6}
        }})
        self.wfile.write(("data: " + finished + "\n\n").encode())
        self.wfile.flush()


with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
    temp = DIRECTORY / "port.new"
    temp.write_text(str(server.server_port))
    temp.rename(DIRECTORY / "port")
    server.serve_forever()
