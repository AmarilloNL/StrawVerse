const test = require("node:test");
const assert = require("node:assert/strict");
const http = require("node:http");
const path = require("node:path");

const { installFetch } = require(path.join(__dirname, "fetch-shim.js"));

// The shim goes on a plain object, so the real global fetch of the test runner stays untouched.
const target = {};
installFetch(target);
const { fetch } = target;

let base;
let server;
const seen = [];

test.before(async () => {
  server = http.createServer((req, res) => {
    let body = "";
    req.on("data", (chunk) => (body += chunk));
    req.on("end", () => {
      seen.push({ method: req.method, url: req.url, headers: req.headers, body });
      if (req.url === "/text") {
        res.writeHead(200, { "Content-Type": "text/plain", "X-Test": "yes" });
        res.end("hello");
      } else if (req.url === "/json") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ a: 1 }));
      } else if (req.url === "/echo") {
        res.writeHead(201);
        res.end(body);
      } else if (req.url === "/redirect") {
        res.writeHead(302, { Location: "/text" });
        res.end();
      } else if (req.url === "/slow") {
        setTimeout(() => res.end("late"), 2000);
      } else {
        res.writeHead(404, "Not Found");
        res.end("missing");
      }
    });
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  base = `http://127.0.0.1:${server.address().port}`;
});

test.after(() => {
  server.closeAllConnections();
  server.close();
});

test("GET returns status, headers and text", async () => {
  const res = await fetch(`${base}/text`);
  assert.equal(res.ok, true);
  assert.equal(res.status, 200);
  assert.equal(res.statusText, "OK");
  assert.equal(res.url, `${base}/text`);
  assert.equal(res.headers.get("x-test"), "yes");
  assert.equal(res.headers.get("Content-Type"), "text/plain");
  assert.equal(res.headers.has("X-TEST"), true);
  assert.equal(res.headers.get("nope"), null);
  const keys = [];
  res.headers.forEach((_value, key) => keys.push(key));
  assert.ok(keys.includes("x-test"));
  assert.ok([...res.headers.entries()].some(([k, v]) => k === "x-test" && v === "yes"));
  assert.equal(await res.text(), "hello");
});

test("json() parses", async () => {
  const res = await fetch(`${base}/json`);
  assert.deepEqual(await res.json(), { a: 1 });
  const buf = await (await fetch(`${base}/json`)).arrayBuffer();
  assert.ok(buf instanceof ArrayBuffer);
  assert.equal(Buffer.from(buf).toString(), '{"a":1}');
});

test("POST sends body and headers", async () => {
  const res = await fetch(`${base}/echo`, {
    method: "POST",
    headers: { "Content-Type": "application/json", "X-Custom": "1" },
    body: '{"x":2}',
  });
  assert.equal(res.status, 201);
  assert.equal(await res.text(), '{"x":2}');
  const req = seen.at(-1);
  assert.equal(req.method, "POST");
  assert.equal(req.headers["content-type"], "application/json");
  assert.equal(req.headers["x-custom"], "1");
  assert.equal(req.headers["content-length"], "7");
});

test("follows 302 to final url", async () => {
  const res = await fetch(`${base}/redirect`);
  assert.equal(res.status, 200);
  assert.equal(res.url, `${base}/text`);
  assert.equal(await res.text(), "hello");
  const manual = await fetch(`${base}/redirect`, { redirect: "manual" });
  assert.equal(manual.status, 302);
  await assert.rejects(fetch(`${base}/redirect`, { redirect: "error" }), TypeError);
});

test("abort rejects with AbortError", async () => {
  const controller = new AbortController();
  const pending = fetch(`${base}/slow`, { signal: controller.signal });
  setTimeout(() => controller.abort(), 50);
  await assert.rejects(pending, { name: "AbortError" });
  const aborted = new AbortController();
  aborted.abort();
  await assert.rejects(fetch(`${base}/text`, { signal: aborted.signal }), { name: "AbortError" });
});

test("non-2xx sets ok=false", async () => {
  const res = await fetch(`${base}/missing`);
  assert.equal(res.ok, false);
  assert.equal(res.status, 404);
  assert.equal(res.statusText, "Not Found");
  assert.equal(await res.text(), "missing");
});

test("gives up like a network failure when the server goes quiet", async () => {
  const quick = {};
  installFetch(quick, { timeoutMs: 100 });
  const started = Date.now();
  await assert.rejects(quick.fetch(`${base}/slow`), (err) => {
    assert.ok(err instanceof TypeError);
    assert.equal(err.message, "fetch failed");
    assert.equal(err.cause?.code, "ETIMEDOUT");
    return true;
  });
  assert.ok(Date.now() - started < 1500);
});
