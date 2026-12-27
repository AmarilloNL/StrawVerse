const test = require("node:test");
const assert = require("node:assert/strict");
const path = require("node:path");

const { iosRoute, createVerificationGuard } = require(path.join(__dirname, "cf-route.js"));

const platform = Object.getOwnPropertyDescriptor(process, "platform");
function on(name, fn) {
  Object.defineProperty(process, "platform", { ...platform, value: name });
  try {
    return fn();
  } finally {
    Object.defineProperty(process, "platform", platform);
  }
}
const attached = { bridgeAttached: true, background: false };

test("on iOS only the Cloudflare provider hosts go through the app", () => {
  on("ios", () => {
    for (const url of [
      "https://animepahe.ru/api?m=search&q=x",
      "https://www.animepahe.si/anime/abc",
      "https://i.animepahe.ru/posters/a.jpg",
      "https://kwik.cx/e/abc",
      "https://kwik.si/f/abc",
    ]) {
      assert.equal(iosRoute({ url }, attached), "native", url);
    }
    for (const url of [
      "https://anikoto.tv/search?q=x",
      "https://api.github.com/repos/x/y",
      "https://notanimepahe.com/",
      "https://kwikcdn.example/x.m3u8",
      "http://127.0.0.1:18546/ci.m3u8",
    ]) {
      assert.equal(iosRoute({ url }, attached), "node", url);
    }
  });
});

test("on iOS a host whose check passed (its cf_clearance is in the request) goes through the app", () => {
  on("ios", () => {
    const url = "http://127.0.0.1:18547/protected";
    assert.equal(iosRoute({ url, headers: { Cookie: "a=1; cf_clearance=x" } }, attached), "native");
    assert.equal(iosRoute({ url, headers: { cookie: "cf_clearance=x" } }, attached), "native");
    // AxiosHeaders
    assert.equal(iosRoute({ url, headers: { get: (k) => (k === "cookie" ? "cf_clearance=x" : undefined) } }, attached), "native");
    assert.equal(iosRoute({ url, headers: { Cookie: "not_cf_clearance=x" } }, attached), "node");
  });
});

test("on iOS streams, direct requests, background downloads and a detached page stay on Node", () => {
  on("ios", () => {
    const url = "https://animepahe.ru/api?m=release";
    assert.equal(iosRoute({ url, responseType: "stream" }, attached), "node");
    assert.equal(iosRoute({ url, strawverseDirectHttp: true }, attached), "node");
    assert.equal(iosRoute({ url }, { bridgeAttached: true, background: true }), "node");
    // No page on the SSE bridge (the app is in the background): no wait for an answer that can't come
    assert.equal(iosRoute({ url }, { bridgeAttached: false, background: false }), "node");
    assert.equal(iosRoute({ url: "file:///etc/hosts" }, attached), "node");
    assert.equal(iosRoute({ url: "not a url" }, attached), "node");
  });
});

test("other platforms are left to their own adapter", () => {
  for (const name of ["android", "win32", "linux", "darwin"]) {
    on(name, () => {
      assert.equal(iosRoute({ url: "https://animepahe.ru/api" }, attached), null, name);
      assert.equal(iosRoute({ url: "https://anikoto.tv/" }, attached), null, name);
      assert.equal(iosRoute({ url: "https://kwik.cx/e/a", responseType: "stream" }, attached), null, name);
    });
  }
});

test("a domain still challenged within a minute of its check fails with a clear error and no new sheet", () => {
  let now = 1_000_000;
  const guard = createVerificationGuard({ now: () => now });
  assert.equal(guard.stillBlocked("animepahe.ru"), null, "never checked: the sheet may open");
  guard.passed("animepahe.ru");
  now += 59_000;
  const error = guard.stillBlocked("animepahe.ru");
  assert.ok(error instanceof Error);
  assert.equal(error.message, "AnimePahe is still blocked after verification. Try again in a minute.");
  assert.equal(error.code, "CF_STILL_BLOCKED");
  assert.equal(error.notify, true, "the first one is shown to the user");
  assert.equal(guard.stillBlocked("animepahe.ru").notify, false, "once per check, not per request");
  assert.equal(guard.stillBlocked("kwik.cx"), null, "another domain is not affected");
  now += 2_000;
  assert.equal(guard.stillBlocked("animepahe.ru"), null, "after a minute the sheet may open again");
  // A new pass shows its own message again
  guard.passed("animepahe.ru");
  assert.equal(guard.stillBlocked("animepahe.ru").notify, true);
  guard.passed("kwik.cx");
  assert.equal(guard.stillBlocked("kwik.cx").message, "Kwik is still blocked after verification. Try again in a minute.");
  guard.passed("127.0.0.1");
  assert.equal(guard.stillBlocked("127.0.0.1").message, "127.0.0.1 is still blocked after verification. Try again in a minute.");
});
