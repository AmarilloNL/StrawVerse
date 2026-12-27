# CI only: a stand-in for a Cloudflare check page, never Cloudflare itself. ios.yml serves it on
# 127.0.0.1 for AppUITests/VerificationUITests.swift: its button sets an HttpOnly cf_clearance, as a
# passed check does, and the verification sheet must notice it. Logs nothing.
import http.server
import secrets
import sys

PAGE = b"""<!doctype html><meta name="viewport" content="width=device-width">
<title>Check</title><form method="post" action="/pass"><button type="submit">Pass the check</button></form>"""
PASSED = b"""<!doctype html><meta name="viewport" content="width=device-width"><title>Passed</title><p>Passed</p>"""


class Handler(http.server.BaseHTTPRequestHandler):
    def answer(self, body, cookies=()):
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.send_header("Content-Length", str(len(body)))
        for cookie in cookies:
            self.send_header("Set-Cookie", cookie)
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self.answer(PAGE)

    def do_POST(self):
        self.answer(PASSED, [
            f"cf_clearance={secrets.token_hex(16)}; Path=/; HttpOnly",
            f"__cf_bm={secrets.token_hex(8)}; Path=/; HttpOnly",
        ])

    def log_message(self, *args):
        pass


http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
