#!/usr/bin/env python3
# Live log collector for the iOS client: FileLogger POSTs each line here
# (FLOGSetServer points it at the streaming Mac, port 30000). Prints to
# stdout; /clear truncates the on-device file and is acknowledged only.
import http.server
import socketserver

PORT = 30000


class LogHandler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        length = int(self.headers.get("Content-Length", 0))
        body = self.rfile.read(length).decode("utf-8", "replace")
        if self.path != "/clear":
            print(body, flush=True)
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"OK")

    def log_message(self, *args):
        pass


socketserver.TCPServer.allow_reuse_address = True
with socketserver.TCPServer(("", PORT), LogHandler) as server:
    print("listening on :%d" % PORT, flush=True)
    server.serve_forever()
