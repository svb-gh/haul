"""Local HTTP server that imitates file-host behavior, so tests never need the internet.

Development only. Standard library only. Always run it as:
    python -I range_server.py --root <dir> --port 0
"""

import argparse
import json
import os
import re
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, quote, unquote

CHUNK_SIZE = 65536
HTML_PAGE = b"<!DOCTYPE html>\n<html><head><title>Test page</title></head><body>Not a file.</body></html>\n"


def utf8(text):
    # http.server reads the request as Latin-1. Some clients send raw UTF-8.
    return text.encode("latin-1").decode("utf-8", "replace")


def parse_range(header, size):
    """Returns (first, last) for one satisfiable byte range, otherwise None."""
    match = re.fullmatch(r"bytes=([0-9]*)-([0-9]*)", header.strip())
    if not match:
        return None
    first, last = match.groups()
    if first:
        first = int(first)
        if first >= size or (last and int(last) < first):
            return None
        return first, min(int(last), size - 1) if last else size - 1
    if last and int(last) > 0 and size > 0:
        return max(size - int(last), 0), size - 1
    return None


def find_file(root, url_path):
    """Maps a request path to a file under root. Returns None for anything else."""
    parts = unquote(url_path, errors="replace").split("/")
    # One leading slash is the normal form. A second one makes the rest an absolute path.
    if len(parts) < 2 or parts[0] != "":
        return None
    for part in parts[1:]:
        # Windows drops trailing dots and spaces, so ".. " would also mean "..".
        # A colon means a drive or an alternate data stream.
        if not part or part[-1] in ". " or any(char in part for char in "\\:\0"):
            return None
    try:
        path = os.path.realpath(os.path.join(root, *parts[1:]))
        # Catches links that lead outside, and device names such as NUL.
        if os.path.commonpath([root, path]) != root or not os.path.isfile(path):
            return None
    except (OSError, ValueError):
        return None
    return path


class Server(ThreadingHTTPServer):
    daemon_threads = True
    # A download tool opens many connections at once.
    request_queue_size = 64

    def __init__(self, address, handler, root):
        super().__init__(address, handler)
        self.root = root
        self.lock = threading.Lock()
        self.active = {}
        self.seen = {}

    def count_request(self, path):
        """Returns how many requests this path has had, this one included."""
        with self.lock:
            self.seen[path] = self.seen.get(path, 0) + 1
            return self.seen[path]

    def enter(self, path, limit):
        with self.lock:
            count = self.active.get(path, 0)
            if limit is not None and count >= limit:
                return False
            self.active[path] = count + 1
            return True

    def leave(self, path):
        with self.lock:
            self.active[path] -= 1

    def handle_error(self, request, client_address):
        # Clients that hang up are an expected part of the tests.
        if not isinstance(sys.exc_info()[1], ConnectionError):
            super().handle_error(request, client_address)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_request(self, code="-", size="-"):
        # The query is left out, so a log never repeats cookie or referer values.
        path = getattr(self, "path", "-").split("?", 1)[0]
        headers = getattr(self, "headers", None)
        byte_range = headers.get("Range", "-") if headers else "-"
        line = f"{self.command or '-'} {path} {int(code)} {byte_range}"
        sys.stderr.write(line.encode("ascii", "backslashreplace").decode("ascii") + "\n")
        sys.stderr.flush()

    def log_message(self, format, *args):
        pass

    def do_GET(self):
        self.respond()

    def do_HEAD(self):
        self.respond()

    def respond(self):
        path, _, query = self.path.partition("?")
        options = {key: values[-1] for key, values in parse_qs(utf8(query), keep_blank_values=True).items()}
        numbers = {}
        for key in ("status", "rate", "stall_after", "drop_after", "max_conns", "fail_first"):
            if key in options:
                value = options[key]
                lowest = {"status": 400, "rate": 1}.get(key, 0)
                if not re.fullmatch(r"[0-9]+", value) or int(value) < lowest:
                    # A mistake in a test should be visible, not silently ignored.
                    self.send_empty(400)
                    return
                numbers[key] = int(value)

        key = unquote(path)
        # Every request counts, whatever its query, so a later link to the same path isn't "first" again.
        if self.server.count_request(key) <= numbers.get("fail_first", 0):
            self.send_empty(503)
            return
        if not self.server.enter(key, numbers.get("max_conns")):
            self.send_empty(503)
            return

        released = False

        def release():
            nonlocal released
            if not released:
                released = True
                self.server.leave(key)

        try:
            self.serve(path, options, numbers, release)
        finally:
            release()

    def serve(self, path, options, numbers, release):
        need_referer = options.get("need_referer")
        need_cookie = options.get("need_cookie")
        referer = utf8(self.headers.get("Referer", ""))
        cookie = utf8("; ".join(self.headers.get_all("Cookie", [])))
        if (need_referer is not None and referer != need_referer) or (
            need_cookie is not None and need_cookie not in cookie
        ):
            release()
            self.send_empty(403)
            return
        if "status" in numbers:
            release()
            self.send_empty(numbers["status"])
            return

        headers = {}
        if "cd" in options:
            headers["Content-Disposition"] = "attachment; filename*=UTF-8''" + quote(options["cd"], safe="")

        if options.get("html") == "1":
            headers["Content-Type"] = "text/html; charset=utf-8"
            self.send_start(200, headers, len(HTML_PAGE), release)
            if self.command == "GET":
                release()
                self.wfile.write(HTML_PAGE)
            return

        file_path = find_file(self.server.root, path)
        if file_path is None:
            release()
            self.send_empty(404)
            return

        with open(file_path, "rb") as file:
            size = os.fstat(file.fileno()).st_size
            headers["Content-Type"] = "application/octet-stream"
            status, first, length = 200, 0, size
            if options.get("norange") != "1":
                headers["Accept-Ranges"] = "bytes"
                requested = self.headers.get("Range")
                if requested is not None:
                    found = parse_range(requested, size)
                    if found is None:
                        release()
                        self.send_empty(416, {"Content-Range": f"bytes */{size}"})
                        return
                    status, first, length = 206, found[0], found[1] - found[0] + 1
                    headers["Content-Range"] = f"bytes {found[0]}-{found[1]}/{size}"
            self.send_start(status, headers, length, release)
            if self.command == "GET":
                file.seek(first)
                self.send_body(file, length, numbers, release)

    def send_start(self, status, headers, length, release):
        if self.command == "HEAD":
            release()
        self.send_response(status)
        for name, value in headers.items():
            self.send_header(name, value)
        self.send_header("Content-Length", str(length))
        self.end_headers()

    def send_empty(self, status, headers=None):
        self.send_response(status)
        for name, value in (headers or {}).items():
            self.send_header(name, value)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def send_body(self, file, length, numbers, release):
        stall_after = numbers.get("stall_after", length)
        drop_after = numbers.get("drop_after", length)
        limit = min(length, stall_after, drop_after)
        rate = numbers.get("rate")
        # About ten chunks a second keeps a throttled body steady.
        chunk_size = CHUNK_SIZE if rate is None else max(1, min(CHUNK_SIZE, rate // 10))

        started = time.monotonic()
        sent = 0
        while sent < limit:
            data = file.read(min(chunk_size, limit - sent))
            if not data:
                break
            sent += len(data)
            if rate is not None:
                time.sleep(max(0.0, started + sent / rate - time.monotonic()))
            if sent == length:
                # Freed before the last bytes leave, so the client's next request can't arrive too early.
                release()
            self.wfile.write(data)

        if sent == length:
            return
        self.close_connection = True
        if stall_after < drop_after:
            # Nothing more is sent. recv returns nothing once the client disconnects.
            while self.connection.recv(CHUNK_SIZE):
                pass


def main():
    parser = argparse.ArgumentParser(description="Local test server for Haul.")
    parser.add_argument("--root", required=True, help="folder with the files to serve")
    parser.add_argument("--port", type=int, default=0, help="0 means any free port")
    arguments = parser.parse_args()

    root = os.path.realpath(arguments.root)
    if not os.path.isdir(root):
        parser.error("--root is not a folder")

    # Loopback only: the server must never be reachable from the network.
    with Server(("127.0.0.1", arguments.port), Handler, root) as server:
        print(json.dumps({"port": server.server_address[1]}), flush=True)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass


if __name__ == "__main__":
    main()
