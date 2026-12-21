"""A backend stub for check.sh: answers every GET with a JSON body that counts its requests.

The response is read from the state file named by the first argument on each request: line 1
is the Cache-Control a 200 carries, line 2 the status. GET /hits answers the request counts.
"""
import http.server
import json
import sys
import threading

STATE = sys.argv[1]
PORT = int(sys.argv[2])
hits = {}
lock = threading.Lock()


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/hits":
            self.answer(200, json.dumps(hits).encode(), None)
            return
        with open(STATE) as state:
            cache_control, status = state.read().splitlines()[:2]
        with lock:
            hits[self.path] = hits.get(self.path, 0) + 1
            count = hits[self.path]
        body = json.dumps({"path": self.path, "hit": count, "pad": "x" * 2000}).encode()
        self.answer(int(status), body, cache_control if status == "200" else None)

    def answer(self, status, body, cache_control):
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        if cache_control:
            self.send_header("Cache-Control", cache_control)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


http.server.ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
