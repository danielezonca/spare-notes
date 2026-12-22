#!/usr/bin/env python3
"""Stdlib-only mock OpenAI upstream for the standalone PoC demo.

This is a test fixture, not a model server. It exists so the standalone
`praxis` CLI/server path can be exercised without a real provider.

Security properties:
  * the expected provider token is read from a file and compared in memory;
  * the capture file records only booleans about credential headers, never
    the header values;
  * the capture file and port file are created mode 0600;
  * SIGTERM/SIGINT shut the listener down cleanly.
"""

import argparse
import hmac
import json
import os
import signal
import stat
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MARKER = "hello from mock upstream"
MAX_REQUEST_BYTES = 4 * 1024 * 1024


def write_private(path, data):
    """Atomically write *data* to *path* with mode 0600."""
    directory = os.path.dirname(os.path.abspath(path)) or "."
    fd, temporary = tempfile.mkstemp(prefix=".mock-upstream-", dir=directory)
    try:
        os.fchmod(fd, stat.S_IRUSR | stat.S_IWUSR)
        with os.fdopen(fd, "wb") as handle:
            handle.write(data)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temporary, path)
    except BaseException:
        try:
            os.unlink(temporary)
        except OSError:
            pass
        raise


def read_token(path):
    """Read one non-empty, single-line token without logging it."""
    with open(path, "rb") as handle:
        value = handle.read()
    if value.endswith(b"\n"):
        value = value[:-1]
    if value.endswith(b"\r"):
        value = value[:-1]
    if not value:
        raise ValueError("token file is empty: %s" % path)
    if b"\x00" in value or b"\n" in value or b"\r" in value:
        raise ValueError("token file must contain exactly one line: %s" % path)
    return value


def open_capture(path):
    descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
    os.fchmod(descriptor, stat.S_IRUSR | stat.S_IWUSR)
    return os.fdopen(descriptor, "a", encoding="utf-8")


class MockHTTPServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, address, expected_token, capture_stream):
        self.expected_authorization = b"Bearer " + expected_token
        self.capture_stream = capture_stream
        self.capture_lock = threading.Lock()
        super().__init__(address, MockHandler)

    def record(self, entry):
        line = json.dumps(entry, sort_keys=True, separators=(",", ":"))
        with self.capture_lock:
            self.capture_stream.write(line + "\n")
            self.capture_stream.flush()


class MockHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "PraxisMockUpstream/1.0"
    sys_version = ""

    # Never write request lines or headers to stderr: headers carry credentials.
    def log_message(self, fmt, *args):
        pass

    def log_error(self, fmt, *args):
        pass

    def send_json(self, status, payload):
        body = json.dumps(payload, separators=(",", ":")).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        if self.close_connection:
            self.send_header("Connection", "close")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def credential_flags(self):
        values = self.headers.get_all("Authorization") or []
        encoded = [value.encode("latin-1", "replace") for value in values]
        expected = self.server.expected_authorization
        matches = [hmac.compare_digest(value, expected) for value in encoded]
        upstream_ok = len(values) == 1 and matches[0]
        # A consumer credential is any Authorization value other than the
        # configured provider credential. Raw values are never recorded.
        consumer_authorization = any(not matched for matched in matches)
        consumer_x_api_key = bool(self.headers.get_all("x-api-key"))
        return upstream_ok, consumer_authorization, consumer_x_api_key

    def record_request(self, status, model, body, flags):
        upstream_ok, consumer_authorization, consumer_x_api_key = flags
        self.server.record(
            {
                "timestamp": time.time(),
                "method": self.command,
                "path": self.path,
                "model": model,
                "upstream_credential_ok": upstream_ok,
                "consumer_authorization_present": consumer_authorization,
                "consumer_x_api_key_present": consumer_x_api_key,
                "request_body": body,
                "response_status": status,
            }
        )

    def do_GET(self):
        self.handle_read_only()

    def do_HEAD(self):
        self.handle_read_only()

    def do_PUT(self):
        self.handle_unexpected()

    def do_DELETE(self):
        self.handle_unexpected()

    def do_PATCH(self):
        self.handle_unexpected()

    def do_OPTIONS(self):
        self.handle_unexpected()

    def handle_read_only(self):
        flags = self.credential_flags()
        path = self.path.split("?", 1)[0]
        if path == "/health":
            self.record_request(200, None, None, flags)
            self.send_json(200, {"status": "ok", "service": "mock-upstream"})
            return
        self.record_request(404, None, None, flags)
        self.send_json(
            404,
            {"error": {"code": "not_found", "message": "unknown mock path"}},
        )

    def handle_unexpected(self):
        flags = self.credential_flags()
        # The request body (if any) is deliberately not consumed.
        self.close_connection = True
        self.record_request(404, None, None, flags)
        self.send_json(
            404,
            {"error": {"code": "not_found", "message": "unknown mock path"}},
        )

    def do_POST(self):
        flags = self.credential_flags()
        path = self.path.split("?", 1)[0]
        if path != "/v1/chat/completions":
            # The request body (if any) is deliberately not consumed.
            self.close_connection = True
            self.record_request(404, None, None, flags)
            self.send_json(
                404,
                {"error": {"code": "not_found", "message": "unknown mock path"}},
            )
            return

        length_header = self.headers.get("Content-Length")
        try:
            length = int(length_header) if length_header is not None else 0
        except ValueError:
            length = -1
        if length < 0:
            self.close_connection = True
            self.record_request(400, None, None, flags)
            self.send_json(
                400,
                {"error": {"code": "invalid_request", "message": "bad length"}},
            )
            return
        if length > MAX_REQUEST_BYTES:
            self.close_connection = True
            self.record_request(413, None, None, flags)
            self.send_json(
                413,
                {"error": {"code": "payload_too_large", "message": "body too large"}},
            )
            return

        raw = self.rfile.read(length) if length else b""
        try:
            body = json.loads(raw.decode("utf-8")) if raw else None
        except (UnicodeDecodeError, ValueError):
            body = None
        model = body.get("model") if isinstance(body, dict) else None

        upstream_ok = flags[0]
        if not upstream_ok:
            self.record_request(401, model, body, flags)
            self.send_json(
                401,
                {
                    "error": {
                        "code": "invalid_upstream_credential",
                        "message": "upstream credential check failed",
                        "type": "authentication_error",
                    }
                },
            )
            return
        if not isinstance(body, dict) or not isinstance(model, str) or not model:
            self.record_request(400, model, body, flags)
            self.send_json(
                400,
                {
                    "error": {
                        "code": "invalid_request",
                        "message": "JSON body with a model is required",
                    }
                },
            )
            return
        if body.get("stream") is True:
            self.record_request(400, model, body, flags)
            self.send_json(
                400,
                {
                    "error": {
                        "code": "mock_streaming_unsupported",
                        "message": "the mock only serves buffered responses",
                    }
                },
            )
            return

        response = {
            "id": "chatcmpl-mock-0001",
            "object": "chat.completion",
            "created": 0,
            "model": model,
            "choices": [
                {
                    "index": 0,
                    "message": {"role": "assistant", "content": MARKER},
                    "finish_reason": "stop",
                }
            ],
            "usage": {"prompt_tokens": 7, "completion_tokens": 5, "total_tokens": 12},
        }
        self.record_request(200, model, body, flags)
        self.send_json(200, response)


def self_test_request(port, method, path, token=None, payload=None):
    headers = {"Accept": "application/json"}
    data = None
    if token is not None:
        headers["Authorization"] = "Bearer " + token.decode("ascii")
    if payload is not None:
        data = json.dumps(payload).encode("utf-8")
        headers["Content-Type"] = "application/json"
    request = urllib.request.Request(
        "http://127.0.0.1:%d%s" % (port, path),
        data=data,
        headers=headers,
        method=method,
    )
    try:
        with urllib.request.urlopen(request, timeout=5) as response:
            return response.status, json.loads(response.read().decode("utf-8"))
    except urllib.error.HTTPError as error:
        return error.code, json.loads(error.read().decode("utf-8"))


def run_self_test():
    with tempfile.TemporaryDirectory(prefix="mock-upstream-self-test-") as directory:
        token_path = os.path.join(directory, "token")
        port_path = os.path.join(directory, "port")
        capture_path = os.path.join(directory, "capture.jsonl")
        token = b"self-test-token-do-not-use"
        write_private(token_path, token + b"\n")
        capture_stream = open_capture(capture_path)
        server = MockHTTPServer(("127.0.0.1", 0), token, capture_stream)
        port = server.server_address[1]
        write_private(port_path, ("%d\n" % port).encode("ascii"))
        thread = threading.Thread(
            target=server.serve_forever,
            kwargs={"poll_interval": 0.05},
            name="mock-self-test-http",
            daemon=True,
        )
        thread.start()
        try:
            status, health = self_test_request(port, "GET", "/health")
            assert status == 200 and health["status"] == "ok", "health check"

            status, chat = self_test_request(
                port,
                "POST",
                "/v1/chat/completions",
                token=token,
                payload={
                    "model": "provider/model-a",
                    "messages": [{"role": "user", "content": "ping"}],
                    "stream": False,
                },
            )
            assert status == 200, "chat status"
            assert chat["choices"][0]["message"]["content"] == MARKER, "marker"
            assert chat["model"] == "provider/model-a", "model echo"
            assert chat["usage"] == {
                "prompt_tokens": 7,
                "completion_tokens": 5,
                "total_tokens": 12,
            }, "usage"

            status, _ = self_test_request(
                port,
                "POST",
                "/v1/chat/completions",
                token=b"wrong-token",
                payload={"model": "provider/model-a"},
            )
            assert status == 401, "bad token must be rejected"

            status, _ = self_test_request(port, "GET", "/not-found")
            assert status == 404, "unknown path must be 404"

            status, stream = self_test_request(
                port,
                "POST",
                "/v1/chat/completions",
                token=token,
                payload={"model": "provider/model-a", "stream": True},
            )
            assert status == 400, "streaming must be rejected"
            assert stream["error"]["code"] == "mock_streaming_unsupported", "stream code"
        finally:
            server.shutdown()
            server.server_close()
            thread.join(timeout=5)
            capture_stream.close()

        for path in (token_path, port_path, capture_path):
            mode = stat.S_IMODE(os.stat(path).st_mode)
            assert mode == 0o600, "%s mode is %o" % (path, mode)
        assert open(port_path).read().strip() == str(port), "port file"

        with open(capture_path, "rb") as handle:
            capture_bytes = handle.read()
        assert token not in capture_bytes, "token leaked into capture"
        assert b"Bearer " not in capture_bytes, "raw authorization leaked into capture"
        entries = [json.loads(line) for line in capture_bytes.splitlines()]
        successful = [
            entry
            for entry in entries
            if entry["path"] == "/v1/chat/completions"
            and entry["response_status"] == 200
        ]
        assert len(successful) == 1, "expected one successful chat capture"
        entry = successful[0]
        assert entry["upstream_credential_ok"] is True, "credential boolean"
        assert entry["consumer_authorization_present"] is False, "consumer auth"
        assert entry["consumer_x_api_key_present"] is False, "consumer x-api-key"
        assert entry["model"] == "provider/model-a", "capture model"
        assert entry["request_body"]["model"] == "provider/model-a", "capture body"
    print("mock_upstream.py self-test: PASS")
    return 0


def parse_args(argv):
    parser = argparse.ArgumentParser(
        description="Stdlib mock OpenAI upstream for the standalone PoC demo."
    )
    parser.add_argument("--bind", default="127.0.0.1", help="listen address")
    parser.add_argument("--port", type=int, default=0, help="listen port (0 = dynamic)")
    parser.add_argument("--port-file", help="write the selected port here (0600)")
    parser.add_argument("--capture", help="append JSON-lines request capture here (0600)")
    parser.add_argument(
        "--expected-token-file",
        help="file containing the expected provider bearer token",
    )
    parser.add_argument(
        "--self-test",
        action="store_true",
        help="run an in-process protocol self-test and exit",
    )
    args = parser.parse_args(argv)
    if args.self_test:
        return args
    missing = [
        name
        for name in ("port_file", "capture", "expected_token_file")
        if not getattr(args, name)
    ]
    if missing:
        parser.error(
            "the following arguments are required unless --self-test is used: "
            + ", ".join("--" + name.replace("_", "-") for name in missing)
        )
    if not (0 <= args.port <= 65535):
        parser.error("--port must be between 0 and 65535")
    return args


def main(argv=None):
    args = parse_args(argv)
    if args.self_test:
        return run_self_test()

    try:
        expected_token = read_token(args.expected_token_file)
    except (OSError, ValueError) as error:
        print("mock_upstream.py: %s" % error, file=sys.stderr)
        return 2

    try:
        capture_stream = open_capture(args.capture)
    except OSError as error:
        print("mock_upstream.py: cannot open capture: %s" % error, file=sys.stderr)
        return 2

    try:
        server = MockHTTPServer(
            (args.bind, args.port), expected_token, capture_stream
        )
    except OSError as error:
        capture_stream.close()
        print("mock_upstream.py: cannot listen: %s" % error, file=sys.stderr)
        return 2

    actual_port = server.server_address[1]
    try:
        write_private(args.port_file, ("%d\n" % actual_port).encode("ascii"))
    except OSError as error:
        server.server_close()
        capture_stream.close()
        print("mock_upstream.py: cannot write port file: %s" % error, file=sys.stderr)
        return 2

    stop = threading.Event()

    def request_stop(signum, frame):
        stop.set()

    signal.signal(signal.SIGTERM, request_stop)
    signal.signal(signal.SIGINT, request_stop)

    thread = threading.Thread(
        target=server.serve_forever,
        kwargs={"poll_interval": 0.1},
        name="mock-upstream-http",
        daemon=True,
    )
    thread.start()
    try:
        while not stop.wait(0.5):
            pass
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=5)
        capture_stream.flush()
        capture_stream.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
