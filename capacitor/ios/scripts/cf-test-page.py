# CI only: a stand-in for a Cloudflare check page, never Cloudflare itself. ios.yml serves it on
# 127.0.0.1 for AppUITests/VerificationUITests.swift. Logs nothing.
# /             a check page whose button sets an HttpOnly cf_clearance, as a passed check does
# /protected    403 with a challenge page unless the request carries a cf_clearance this page set,
#               and the user agent that passed the check
# /always-403   the challenge page, whatever the request carries
# The challenge page passes itself once loaded (its own script posts the form), as a non-interactive
# check does; the app only shows it. POST /reset forgets every cf_clearance this page set.
import http.cookies
import http.server
import secrets
import sys

PAGE = b"""<!doctype html><meta name="viewport" content="width=device-width">
<title>Check</title><form method="post" action="/pass"><button type="submit">Pass the check</button></form>"""
PASSED = b"""<!doctype html><meta name="viewport" content="width=device-width"><title>Passed</title><p>Passed</p>"""
CHALLENGE = b"""<!doctype html><meta name="viewport" content="width=device-width">
<title>Just a moment...</title><p>Checking your browser</p><form method="post" action="/pass"></form>
<script>setTimeout(function () { document.forms[0].submit(); }, 1000);</script>"""
PROTECTED = b"Protected content"

# cf_clearance value -> the user agent that passed the check
issued = {}


class Handler(http.server.BaseHTTPRequestHandler):
    def answer(self, body, status=200, cookies=(), headers=()):
        self.send_response(status)
        self.send_header("Content-Type", "text/html")
        self.send_header("Content-Length", str(len(body)))
        for name, value in headers:
            self.send_header(name, value)
        for cookie in cookies:
            self.send_header("Set-Cookie", cookie)
        self.end_headers()
        self.wfile.write(body)

    def challenge(self):
        self.answer(CHALLENGE, 403, headers=[("cf-mitigated", "challenge")])

    def do_GET(self):
        if self.path == "/always-403":
            return self.challenge()
        if self.path == "/protected":
            jar = http.cookies.SimpleCookie()
            try:
                jar.load(self.headers.get("Cookie", ""))
            except http.cookies.CookieError:
                pass
            token = jar["cf_clearance"].value if "cf_clearance" in jar else None
            if token in issued and issued[token] == self.headers.get("User-Agent", ""):
                return self.answer(PROTECTED)
            return self.challenge()
        self.answer(PAGE)

    def do_POST(self):
        if self.path == "/reset":
            issued.clear()
            return self.answer(b"", 204)
        token = secrets.token_hex(16)
        issued[token] = self.headers.get("User-Agent", "")
        self.answer(PASSED, cookies=[
            f"cf_clearance={token}; Path=/; HttpOnly",
            f"__cf_bm={secrets.token_hex(8)}; Path=/; HttpOnly",
        ])

    def log_message(self, *args):
        pass


http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
