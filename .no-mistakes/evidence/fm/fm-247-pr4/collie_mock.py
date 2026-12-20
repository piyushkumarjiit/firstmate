import http.server, json, sys, urllib.parse
state_path, port_path = sys.argv[1:3]
data = {"asks": {}, "posts": [], "deletes": [], "seq": 0}
def save():
    json.dump(data, open(state_path, "w"))
def load():
    global data
    data = json.load(open(state_path))
save()
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def ok(self):
        if self.headers.get("Authorization") == "Bearer lab-token": return True
        self.send_response(401); self.end_headers(); return False
    def do_POST(self):
        if not self.ok(): return
        load()
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", "0"))))
        data["seq"] += 1; aid = f"ask-{data['seq']}"
        data["asks"][aid] = {"requestId": body["requestId"], "state": "open", "body": body, "answer": None}
        data["posts"].append(body["requestId"]); save()
        self.send_response(201); self.send_header("Content-Type", "application/json"); self.end_headers()
        self.wfile.write(json.dumps({"id": aid}).encode())
    def do_GET(self):
        if not self.ok(): return
        load()
        aid = urllib.parse.urlparse(self.path).path.split("/")[-1]
        a = data["asks"].get(aid)
        if not a: self.send_response(404); self.end_headers(); return
        self.send_response(200); self.end_headers()
        self.wfile.write(json.dumps({"id": aid, "state": a["state"], "answer": a["answer"]}).encode())
    def do_DELETE(self):
        if not self.ok(): return
        load()
        aid = self.path.split("/")[-1]
        data["deletes"].append(aid)
        if aid in data["asks"]: data["asks"][aid]["state"] = "withdrawn"
        save(); self.send_response(200); self.end_headers()
s = http.server.HTTPServer(("127.0.0.1", 0), H)
open(port_path, "w").write(str(s.server_address[1]))
s.serve_forever()
