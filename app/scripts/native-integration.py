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
        begin = 0
        if header:
            match = re.fullmatch(r"bytes=(\d+)-", header)
            if not match or int(match[1]) >= len(DATA):
                self.send_response(416)
                self.send_header("Content-Range", f"bytes */{len(DATA)}")
                self.end_headers()
                return
            begin = int(match[1])
        content = DATA[begin:]
        self.send_response(206 if header else 200)
        self.send_header("Content-Length", str(len(content)))
        self.send_header("Accept-Ranges", "bytes")
        if header:
            self.send_header("Content-Range", f"bytes {begin}-{len(DATA)-1}/{len(DATA)}")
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
