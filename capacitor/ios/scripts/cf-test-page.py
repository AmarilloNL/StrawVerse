# CI only: a stand-in for a Cloudflare check page, never Cloudflare itself. ios.yml serves it on
# 127.0.0.1 for AppUITests/VerificationUITests.swift. Logs nothing.
# /             a check page whose button sets an HttpOnly cf_clearance, as a passed check does
# /protected    403 with a challenge page unless the request carries a cf_clearance this page set,
#               and the user agent that passed the check
# /always-403   the challenge page, whatever the request carries
# The challenge page passes itself once loaded (its own script posts the form), as a non-interactive
# check does; the app only shows it. POST /reset forgets every cf_clearance this page set, and the count below.
# For AppTests (BrowserFetch, the hidden browser page):
# /bytes?status=N  bytes 0-255 with status N and a cf-mitigated header
# /cookies         the Cookie header it got, as the body; sets browser_set=1
# /slow?ms=N       answers after N ms
# /stats           {"root": how often / was asked for}
import http.cookies
import http.server
import json
import secrets
import sys
import threading
import time
import urllib.parse

PAGE = b"""<!doctype html><meta name="viewport" content="width=device-width">
<title>Check</title><form method="post" action="/pass"><button type="submit">Pass the check</button></form>"""
PASSED = b"""<!doctype html><meta name="viewport" content="width=device-width"><title>Passed</title><p>Passed</p>"""
CHALLENGE = b"""<!doctype html><meta name="viewport" content="width=device-width">
<title>Just a moment...</title><p>Checking your browser</p><form method="post" action="/pass"></form>
<script>setTimeout(function () { document.forms[0].submit(); }, 1000);</script>"""
PROTECTED = b"Protected content"

# cf_clearance value -> the user agent that passed the check
issued = {}
root_hits = 0
lock = threading.Lock()


class Handler(http.server.BaseHTTPRequestHandler):
    def answer(self, body, status=200, cookies=(), headers=(), content_type="text/html"):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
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
        global root_hits
        url = urllib.parse.urlsplit(self.path)
        query = dict(urllib.parse.parse_qsl(url.query))
        if url.path == "/bytes":
            return self.answer(bytes(range(256)), int(query.get("status", "200")),
                               headers=[("cf-mitigated", "challenge")], content_type="application/octet-stream")
        if url.path == "/cookies":
            return self.answer(self.headers.get("Cookie", "").encode(), cookies=["browser_set=1; Path=/"],
                               content_type="text/plain")
        if url.path == "/slow":
            time.sleep(int(query.get("ms", "1000")) / 1000)
            return self.answer(b"slow", content_type="text/plain")
        if url.path == "/stats":
            with lock:
                return self.answer(json.dumps({"root": root_hits}).encode(), content_type="application/json")
        if url.path == "/always-403":
            return self.challenge()
        if url.path == "/protected":
            jar = http.cookies.SimpleCookie()
            try:
                jar.load(self.headers.get("Cookie", ""))
            except http.cookies.CookieError:
                pass
            token = jar["cf_clearance"].value if "cf_clearance" in jar else None
            if token in issued and issued[token] == self.headers.get("User-Agent", ""):
                return self.answer(PROTECTED)
            return self.challenge()
        if url.path == "/":
            with lock:
                root_hits += 1
        self.answer(PAGE)

    def do_POST(self):
        global root_hits
        if self.path == "/reset":
            issued.clear()
            with lock:
                root_hits = 0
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
