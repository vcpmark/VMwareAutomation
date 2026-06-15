#!/usr/bin/env python3
"""
Minimal, read-only Redfish mock server for local testing - stdlib only, no deps.

Serves a captured Redfish "mockup" tree (e.g. the Dell iDRAC mockup_client zips):
a GET for /redfish/<path> returns <root>/redfish/<path>/index.json. Read-only
(GET); enough to exercise the rolling-reboot iDRAC pre-check (BIOS / Bios/Settings
/ Jobs) without a real iDRAC.

Usage:
    python mock_redfish_server.py -D <dir-containing-'redfish'> [-H 127.0.0.1] [-p 8000]
"""
import argparse, os
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, unquote

ROOT = None

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass  # quiet

    def _serve(self, body_only):
        rel = unquote(urlparse(self.path).path).strip('/')   # drop query (e.g. $expand)
        candidate = os.path.join(ROOT, rel, 'index.json')
        if not os.path.isfile(candidate):
            direct = os.path.join(ROOT, rel)
            candidate = direct if os.path.isfile(direct) else None
        if not candidate:
            self.send_response(404); self.end_headers(); return
        with open(candidate, 'rb') as f:
            body = f.read()
        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        if body_only:
            self.wfile.write(body)

    def do_GET(self):  self._serve(True)
    def do_HEAD(self): self._serve(False)

if __name__ == '__main__':
    ap = argparse.ArgumentParser(description='Read-only Redfish mockup server (stdlib only).')
    ap.add_argument('-D', '--dir',  required=True, help="directory that contains the 'redfish' folder")
    ap.add_argument('-H', '--host', default='127.0.0.1')
    ap.add_argument('-p', '--port', type=int, default=8000)
    args = ap.parse_args()
    ROOT = os.path.abspath(args.dir)
    print(f"Serving Redfish mockup at http://{args.host}:{args.port} from {ROOT}", flush=True)
    ThreadingHTTPServer((args.host, args.port), Handler).serve_forever()
