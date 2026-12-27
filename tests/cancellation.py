# A stalled blob must not delay reporting a checksum failure on another worker.
import hashlib, http.server, json, subprocess, sys, threading

slow = threading.Event()
closed = threading.Event()
config = b'{"os":"linux","architecture":"arm64","config":{}}'
def digest(data):
    return 'sha256:' + hashlib.sha256(data).hexdigest()

class Registry(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        self.send_response(200)
        self.end_headers()
        if '/manifests/' in self.path:
            self.wfile.write(json.dumps({'schemaVersion': 2, 'config': {'digest':digest(config)},
                'layers':[{'digest':digest(k)} for k in (b'slow', b'wrong')]}).encode())
        elif self.path.endswith(digest(config)):
            self.wfile.write(config)
        elif self.path.endswith(digest(b'slow')):
            slow.set()
            self.connection.settimeout(12)
            if not self.connection.recv(1):
                closed.set()
        elif self.path.endswith(digest(b'wrong')):
            slow.wait(3)
            self.wfile.write(b'bad checksum')

with http.server.ThreadingHTTPServer(('127.0.0.1', 0), Registry) as server:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    proc = subprocess.run([sys.argv[1], 'pull', '127.0.0.1:%d/cancel:latest' % server.server_port],
                          capture_output=True, timeout=8)
    assert proc.returncode and b'wrong checksum' in proc.stderr, proc.stderr
    assert closed.wait(1), 'stalled transfer was not cancelled'
