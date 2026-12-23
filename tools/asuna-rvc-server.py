#!/usr/bin/env python3
"""Warm RVC voice-conversion service for Asuna.

    POST /convert   body: raw WAV bytes -> converted WAV bytes
    GET  /health    -> {"status":"ok"}

Binds 127.0.0.1 only. The RVC model is loaded once at startup and conversion
is serialised with a lock, because torch on CPU is the bottleneck and the
model state is not safe to use from several threads at once.
"""
import argparse
import json
import os
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

DEFAULT_HOST = "127.0.0.1"
DEFAULT_PORT = 5067
# A piper sentence is a few hundred KB; this only stops a runaway client from
# exhausting memory.
MAX_BODY_BYTES = 32 * 1024 * 1024

_converter = None
_convert_lock = threading.Lock()


def _looks_like_wav(body):
    return len(body) >= 12 and body[:4] == b"RIFF" and body[8:12] == b"WAVE"


class Handler(BaseHTTPRequestHandler):
    server_version = "asuna-rvc"

    def log_message(self, fmt, *args):
        sys.stderr.write("asuna-rvc: %s\n" % (fmt % args))

    def _json(self, status, payload):
        body = json.dumps(payload, separators=(",", ":")).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path.split("?", 1)[0] == "/health":
            self._json(200, {"status": "ok"})
        else:
            self._json(404, {"error": "not found"})

    def do_POST(self):
        if self.path.split("?", 1)[0] != "/convert":
            self._json(404, {"error": "not found"})
            return
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            length = 0
        if length <= 0:
            self._json(400, {"error": "empty body: send a WAV file"})
            return
        if length > MAX_BODY_BYTES:
            self._json(413, {"error": "body too large"})
            return
        body = self.rfile.read(length)
        if len(body) != length or not _looks_like_wav(body):
            self._json(400, {"error": "invalid body: expected a WAV file"})
            return
        try:
            # One conversion at a time: the model state is shared and torch on
            # CPU is already using every core.
            with _convert_lock:
                converted = _converter.convert_wav(body)
        except ValueError as error:
            # Bad input (not decodable as WAV, too short): the client's fault.
            self._json(400, {"error": ("invalid audio: %s" % error)[:300]})
            return
        except Exception as error:  # the client gets a short message, not a traceback
            self._json(500, {"error": ("conversion failed: %s" % error)[:300]})
            return
        if not converted:
            self._json(500, {"error": "conversion produced no audio"})
            return
        self.send_response(200)
        self.send_header("Content-Type", "audio/wav")
        self.send_header("Content-Length", str(len(converted)))
        self.end_headers()
        self.wfile.write(converted)


def main():
    parser = argparse.ArgumentParser(
        description="Asuna's warm RVC voice-conversion service"
    )
    parser.add_argument(
        "--host", default=os.environ.get("ASUNA_RVC_HOST", DEFAULT_HOST)
    )
    parser.add_argument(
        "--port",
        type=int,
        default=int(os.environ.get("ASUNA_RVC_PORT", DEFAULT_PORT)),
    )
    args = parser.parse_args()
    # The HTTP server is AF_INET: "::1" would be accepted by the check and then
    # fail at bind time with a confusing error, so only IPv4 loopback names.
    if args.host not in ("127.0.0.1", "localhost"):
        parser.error("asuna-rvc only binds loopback (got --host %s)" % args.host)

    global _converter
    from asuna_rvc.infer import VoiceConverter

    _converter = VoiceConverter()

    httpd = ThreadingHTTPServer((args.host, args.port), Handler)
    httpd.daemon_threads = True
    print("asuna-rvc: listening on %s:%d" % (args.host, args.port), flush=True)
    httpd.serve_forever()


if __name__ == "__main__":
    main()
