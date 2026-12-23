"""Pretends to be the speed test site, at a fixed total speed: speed-server.py PORT MBPS"""
import re, socket, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
rate, lock, free_at = float(sys.argv[2]) * 125000, threading.Lock(), 0.0
def wait(n):
    global free_at
    with lock:
        free_at = max(free_at, time.time()) + n / rate; due = free_at
    time.sleep(max(0, due - time.time()))
class H(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    def log_message(self, *a): pass
    def do_GET(self):
        n = int(re.search(r'bytes=(\d+)', self.path)[1])
        self.send_response(200); self.send_header('Content-Length', str(n)); self.end_headers()
        while n:
            c = min(n, 65536); wait(c); self.wfile.write(b'x' * c); n -= c
    def do_POST(self):
        n = int(self.headers['Content-Length'])
        while n:
            c = min(n, 65536); wait(c); n -= len(self.rfile.read(c))
        self.send_response(200); self.send_header('Content-Length', '0'); self.end_headers()
    def handle(self):
        try: super().handle()
        except OSError: pass
class Server(ThreadingHTTPServer):
    def server_bind(self):
        # Without a limit, one computer talking to itself hides megabytes in buffers,
        # which a real internet connection does not do.
        self.socket.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 262144)
        super().server_bind()
Server(('127.0.0.1', int(sys.argv[1])), H).serve_forever()
