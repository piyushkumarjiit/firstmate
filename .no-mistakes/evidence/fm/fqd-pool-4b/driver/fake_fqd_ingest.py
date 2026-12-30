#!/usr/bin/env python3
"""Disposable stand-in for the FQD dashboard ingest endpoint (/api/local/quota).
Logs every POST body to a JSONL file and echoes the posted status back, as the
real dashboard does on accept. Prints the bound port on stdout."""
import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer

log_path = sys.argv[1]

class H(BaseHTTPRequestHandler):
    def do_POST(self):
        n = int(self.headers.get('Content-Length', '0'))
        raw = self.rfile.read(n).decode('utf-8', 'replace')
        try:
            body = json.loads(raw)
        except Exception:
            body = {"_raw": raw}
        with open(log_path, 'a') as f:
            f.write(json.dumps({"path": self.path,
                                "auth": self.headers.get('Authorization', ''),
                                "body": body}) + "\n")
        out = json.dumps({"ok": True, "status": body.get("status")}).encode()
        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    def log_message(self, *a):
        pass

srv = HTTPServer(('127.0.0.1', 0), H)
print(srv.server_address[1], flush=True)
srv.serve_forever()
