#!/usr/bin/env python3
"""Exercise the real Swift URLSession against a fake local Ollama, without installing a model."""
from __future__ import annotations
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from pathlib import Path
import json
import os
import subprocess
import sys
import threading

ROOT = Path(__file__).resolve().parents[1]
BIN = Path(subprocess.check_output(["swift", "build", "--show-bin-path"], cwd=ROOT, text=True).strip()) / "PlannerTool"
MODE = "ready"
SEEN = []


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def send(self, code, data=b"", headers=None):
        self.send_response(code)
        self.send_header("Content-Length", str(len(data)))
        for key, value in (headers or {}).items():
            self.send_header(key, value)
        self.end_headers()
        try:
            self.wfile.write(data)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def do_GET(self):
        SEEN.append(self.path)
        if self.path != "/api/tags":
            self.send(500)
        elif MODE == "redirect":
            # Would hit a different path if URLSession incorrectly followed the redirect.
            self.send(302, headers={"Location": "http://127.0.0.1:11434/redirect-followed"})
        elif MODE == "large":
            self.send(200, b" " * 2_000_001)
        elif MODE == "missing":
            self.send(200, b'{"models":[]}')
        elif MODE == "broken":
            self.send(200, b'not JSON')
        else:
            self.send(200, b'{"models":[{"name":"qwen3:4b"}]}')

    def do_POST(self):
        SEEN.append(self.path)
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        assert body["model"] == "qwen3:4b" and body["stream"] is False and body["think"] is False
        assert "tools" not in body
        reply = {"reply": "Проверь шаг.", "tasks": []}
        self.send(200, json.dumps({"message": {"content": json.dumps(reply)}, "done_reason": "stop"}).encode())


def main():
    global MODE
    # Never interrupt a real Ollama process. Fail rather than rebind/reconfigure it.
    try:
        server = ThreadingHTTPServer(("127.0.0.1", 11434), Handler)
    except OSError:
        raise SystemExit("Port 11434 is occupied. Stop this TEST; do not kill an existing Ollama.")
    worker = threading.Thread(target=server.serve_forever, daemon=True)
    worker.start()
    try:
        env = dict(os.environ)
        for key in ("http_proxy", "https_proxy", "all_proxy", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY"):
            if sys.platform == "darwin":
                env[key] = "http://127.0.0.1:1"
            else:
                env.pop(key, None)
        env["no_proxy"] = "" if sys.platform == "darwin" else "127.0.0.1"
        env["NO_PROXY"] = env["no_proxy"]
        if sys.platform != "darwin":
            print("NOTE: Linux uses swift-corelibs-foundation. Proxies cleared in test process; macOS CFNetwork proxy controls are NOT verified here.")
        for mode, ready, connected in [("ready", True, True), ("missing", False, True), ("redirect", False, False),
                                       ("large", False, False), ("broken", False, False)]:
            MODE = mode; SEEN.clear()
            run = subprocess.run([str(BIN), "health"], capture_output=True, text=True, env=env, timeout=15, check=True)
            result = json.loads(run.stdout)
            assert result["ready"] is ready and result["connected"] is connected, (mode, result)
            assert SEEN == ["/api/tags"], (mode, SEEN)
            print(f"PASS: actual Swift URLSession /api/tags, {mode}")
        MODE = "ready"; SEEN.clear()
        run = subprocess.run([str(BIN), "chat-test"], capture_output=True, text=True, env=env, timeout=15, check=True)
        assert json.loads(run.stdout) == {"reply": "Проверь шаг.", "tasks": []}
        assert SEEN == ["/api/chat"]
        print("PASS: actual Swift URLSession POST /api/chat with structured response and no tools")
    finally:
        server.shutdown(); server.server_close(); worker.join()


if __name__ == "__main__":
    main()
