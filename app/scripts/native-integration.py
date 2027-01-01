#!/usr/bin/env python3
"""Exercise the native app against a deterministic, range-enabled loopback server."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import argparse
import re
import subprocess
import threading
from pathlib import Path

DATA = bytes(i % 251 for i in range(262144))

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != "/fixture.bin":
            self.send_error(404)
            return
        header = self.headers.get("Range")
        begin, end = 0, len(DATA)-1
        if header:
            match = re.fullmatch(r"bytes=(\d+)-(\d*)", header)
            if not match or int(match[1]) >= len(DATA) or (match[2] and int(match[2]) < int(match[1])):
                self.send_response(416)
                self.send_header("Content-Range", f"bytes */{len(DATA)}")
                self.end_headers()
                return
            begin = int(match[1])
            if match[2]: end = min(end, int(match[2]))
        content = DATA[begin:end+1]
        self.send_response(206 if header else 200)
        self.send_header("Content-Length", str(len(content)))
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("ETag", '"curl-manager-fixture-v1"')
        if header:
            self.send_header("Content-Range", f"bytes {begin}-{end}/{len(DATA)}")
        self.end_headers()
        try:
            self.wfile.write(content)
        except (BrokenPipeError, ConnectionResetError):
            pass
    def log_message(self, *args):
        pass

def main():
    p = argparse.ArgumentParser()
    p.add_argument("--executable", type=Path, required=True)
    args = p.parse_args()
    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            subprocess.run([str(args.executable.resolve()), "--integration-test",
                            f"http://127.0.0.1:{server.server_port}"], check=True, timeout=75)
        finally:
            server.shutdown()
            thread.join()

if __name__ == "__main__":
    main()
