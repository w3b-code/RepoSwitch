"""Feed the real URLSession transport a slow local response during the Swift tests."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import os
import subprocess
import sys
import threading
import time


class DownloadHandler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == '/redirect':
            self.send_response(302)
            self.send_header('Location', '/payload')
            self.send_header('Content-Length', '0')
            self.end_headers()
            return
        if self.path != '/payload':
            self.send_error(404)
            return
        block = bytes(65536)
        self.send_response(200)
        self.send_header('Content-Length', str(16 * len(block)))
        self.end_headers()
        for _ in range(16):
            self.wfile.write(block)
            self.wfile.flush()
            time.sleep(0.1)


with ThreadingHTTPServer(('127.0.0.1', 0), DownloadHandler) as server:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        env = dict(os.environ, REPOSWITCH_TEST_PORT=str(server.server_port))
        subprocess.run([sys.argv[1]], env=env, check=True, timeout=90)
    finally:
        server.shutdown()
