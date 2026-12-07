#!/usr/bin/env python3
"""Throwaway drill target (dd66c01a). Mode file decides the reply: 'ok' -> 200
{"status":"ready"}, anything else -> 503. Binds 127.0.0.1 only."""
import http.server, sys, pathlib
port, mode_file = int(sys.argv[1]), pathlib.Path(sys.argv[2])
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        mode = mode_file.read_text().strip() if mode_file.exists() else "503"
        code, body = (200, b'{"status":"ready"}') if mode == "ok" else (503, b"drill 503 unavailable")
        self.send_response(code); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def log_message(self, fmt, *a): sys.stderr.write("drill-server %s %s\n" % (self.log_date_time_string(), fmt % a))
http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
