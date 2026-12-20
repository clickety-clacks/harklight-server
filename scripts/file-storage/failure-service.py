"""Synthetic S3 failure service; no external accounts, real files or credentials."""
import json
import re
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

EVENTS = []
SIZE = 3 * 1024 * 1024
PREFIX = "/storage/v1/s3"


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def respond(self, status, body=b"", headers=None, size=None):
        self.send_response(status)
        for key, value in (headers or {}).items():
            self.send_header(key, value)
        self.send_header("Content-Length", str(len(body) if size is None else size))
        self.end_headers()
        if self.command != "HEAD":
            try:
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                pass

    def handle_request(self):
        length = int(self.headers.get("Content-Length", 0))
        self.rfile.read(length)
        uri = urlparse(self.path)
        params = parse_qs(uri.query, keep_blank_values=True)
        if uri.path == "/observed":
            return self.respond(200, json.dumps(EVENTS).encode(), {"Content-Type": "application/json"})
        EVENTS.append([self.command, self.path])
        if not uri.path.startswith(PREFIX + "/"):
            return self.respond(404)
        if self.command == "HEAD":
            return self.respond(200, size=20 if "small" in uri.path else SIZE)
        if self.command == "GET":
            start, end = map(int, re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers["Range"]).groups())
            if "getfail" in uri.path and start > 0:
                return self.respond(403, b"<Error><Code>AccessDenied</Code></Error>")
            return self.respond(206, b"x" * (end - start + 1))
        if self.command == "POST" and "uploads" in params:
            return self.respond(200, b"<InitiateMultipartUploadResult><Bucket>fixture</Bucket><Key>fixture</Key><UploadId>synthetic-upload</UploadId></InitiateMultipartUploadResult>")
        if self.command == "PUT" and "partNumber" in params:
            if "partfail" in uri.path and params["partNumber"] != ["1"]:
                return self.respond(403, b"<Error><Code>AccessDenied</Code></Error>")
            if "slowpart" in uri.path:
                time.sleep(0.1)
            return self.respond(200, headers={"ETag": '"synthetic-etag"'})
        if self.command == "POST" and "uploadId" in params:
            if "completefail" in uri.path:
                return self.respond(500, b"<Error><Code>InternalError</Code></Error>")
            if "complete200" in uri.path:
                return self.respond(200, b"<Error><Code>InternalError</Code></Error>")
            return self.respond(200, b"<CompleteMultipartUploadResult><ETag>synthetic-etag</ETag></CompleteMultipartUploadResult>")
        return self.respond(204)

    do_GET = do_HEAD = do_POST = do_PUT = do_DELETE = handle_request


ThreadingHTTPServer(("0.0.0.0", 5001), Handler).serve_forever()
