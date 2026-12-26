const test = require("node:test");
const assert = require("node:assert/strict");
const net = require("node:net");
const path = require("node:path");

const SHIM = path.join(__dirname, "bridge.js");
const SECRET = "ab".repeat(32);

// The shim logs each socket close; every test closes its fake server, so keep the output clean.
test.mock.method(console, "error", () => {});

// Starts a fake Swift side on a random loopback port and loads a fresh copy of the shim against it.
// `connected` is the first connection; `connection(n)` waits for the n-th (1-based) one.
async function withBridge(t) {
  const lines = [];
  const sockets = [];
  const waiters = [];
  const wake = () => waiters.splice(0).forEach((w) => w());
  const server = net.createServer((socket) => {
    let buffered = "";
    sockets.push(socket);
    socket.setEncoding("utf8");
    socket.on("data", (chunk) => {
      buffered += chunk;
      let i;
      while ((i = buffered.indexOf("\n")) !== -1) {
        lines.push(JSON.parse(buffered.slice(0, i)));
        buffered = buffered.slice(i + 1);
      }
      wake();
    });
    wake();
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  t.after(() => {
    sockets.forEach((s) => s.destroy());
    server.close();
  });

  process.env.STRAWVERSE_BRIDGE_PORT = String(server.address().port);
  process.env.STRAWVERSE_BRIDGE_SECRET = SECRET;
  delete require.cache[SHIM];
  const bridge = require(SHIM);

  const until = async (ready) => {
    while (!ready()) await new Promise((r) => waiters.push(r));
  };
  const receive = async (count) => {
    await until(() => lines.length >= count);
    return lines.slice(0, count);
  };
  const connection = async (n) => {
    await until(() => sockets.length >= n);
    return sockets[n - 1];
  };
  return { bridge, server, connected: connection(1), connection, receive };
}

// The next db-response the shim delivers.
const nextResponse = (bridge) =>
  new Promise((resolve) => bridge.channel.once("db-response", resolve));

test("sends hello with secret first", async (t) => {
  const { bridge, receive } = await withBridge(t);
  bridge.channel.send("server-ready", { port: 9545 });
  const [hello, ready] = await receive(2);
  assert.deepEqual(hello, { event: "hello", payload: { secret: SECRET } });
  assert.deepEqual(ready, { event: "server-ready", payload: { port: 9545 } });
});

test("queues messages sent before connect", async (t) => {
  const { bridge, receive } = await withBridge(t);
  bridge.channel.send("db-init", { requestId: 1 });
  bridge.channel.send("db-query", { requestId: 2, sql: "SELECT 1" });
  const lines = await receive(3);
  assert.deepEqual(
    lines.map((l) => l.event),
    ["hello", "db-init", "db-query"],
  );
  assert.deepEqual(lines[2].payload, { requestId: 2, sql: "SELECT 1" });
});

test("delivers events to listeners", async (t) => {
  const { bridge, connected } = await withBridge(t);
  const got = new Promise((resolve) =>
    bridge.channel.addListener("db-response", resolve),
  );
  const removed = () => assert.fail("removed listener was called");
  bridge.channel.addListener("db-response", removed);
  bridge.channel.removeListener("db-response", removed);
  (await connected).write(
    JSON.stringify({ event: "db-response", payload: { requestId: 7, result: [1] } }) + "\n",
  );
  assert.deepEqual(await got, { requestId: 7, result: [1] });
});

test("splits on newlines across chunks", async (t) => {
  const { bridge, connected } = await withBridge(t);
  const got = [];
  const both = new Promise((resolve) =>
    bridge.channel.addListener("native-response", (p) => {
      got.push(p);
      if (got.length === 2) resolve();
    }),
  );
  const socket = await connected;
  const a = JSON.stringify({ event: "native-response", payload: { requestId: 1, text: "é😀" } });
  const b = JSON.stringify({ event: "native-response", payload: { requestId: 2 } });
  const bytes = Buffer.from(a + "\n" + b + "\n");
  const cut = Buffer.byteLength(a) - 3; // inside the multi-byte emoji
  socket.write(bytes.subarray(0, cut));
  await new Promise((r) => setTimeout(r, 20));
  socket.write(bytes.subarray(cut));
  await both;
  assert.deepEqual(got, [{ requestId: 1, text: "é😀" }, { requestId: 2 }]);
});

test("getDataPath returns STRAWVERSE_DATA_DIR", async (t) => {
  const { bridge, connected } = await withBridge(t);
  await connected;
  process.env.STRAWVERSE_DATA_DIR = "/tmp/strawverse-data";
  assert.equal(bridge.getDataPath(), "/tmp/strawverse-data");
});

test("a throwing listener doesn't block the next message", { timeout: 3000 }, async (t) => {
  const { bridge, connected } = await withBridge(t);
  // Like capacitor-nodejs, a listener's throw surfaces as an uncaught exception (main.js logs those).
  const thrown = [];
  const original = process.listeners("uncaughtException");
  process.removeAllListeners("uncaughtException");
  process.on("uncaughtException", (e) => thrown.push(e.message));
  t.after(() => {
    process.removeAllListeners("uncaughtException");
    original.forEach((l) => process.on("uncaughtException", l));
  });
  bridge.channel.addListener("boom", () => {
    throw new Error("listener failed");
  });
  const got = new Promise((resolve) => bridge.channel.addListener("db-response", resolve));
  (await connected).write(
    JSON.stringify({ event: "boom", payload: {} }) +
      "\n" +
      JSON.stringify({ event: "db-response", payload: { requestId: 1 } }) +
      "\n",
  );
  assert.deepEqual(await got, { requestId: 1 });
  assert.deepEqual(thrown, ["listener failed"]);
});

test("ignores malformed lines and an unheard error event", { timeout: 3000 }, async (t) => {
  const { bridge, connected } = await withBridge(t);
  const got = new Promise((resolve) => bridge.channel.addListener("db-response", resolve));
  (await connected).write(
    "null\n" +
      "42\n" +
      JSON.stringify({ payload: {} }) +
      "\n" +
      JSON.stringify({ event: "error", payload: { message: "nobody listens" } }) +
      "\n" +
      JSON.stringify({ event: "db-response", payload: { requestId: 2 } }) +
      "\n",
  );
  assert.deepEqual(await got, { requestId: 2 });
});

test("fails in-flight db requests at once when the connection drops", { timeout: 3000 }, async (t) => {
  const { bridge, connected, receive } = await withBridge(t);
  const socket = await connected;
  bridge.channel.send("db-query", { requestId: 4, sql: "SELECT 1" });
  bridge.channel.send("db-run", { requestId: 5, sql: "UPDATE x" });
  await receive(3);
  // 4 is answered before the drop, so only 5 is still in flight.
  let answered = nextResponse(bridge);
  socket.write(JSON.stringify({ event: "db-response", payload: { requestId: 4, result: [] } }) + "\n");
  assert.deepEqual(await answered, { requestId: 4, result: [] });

  const failed = [];
  bridge.channel.on("db-response", (p) => failed.push(p));
  socket.destroy();
  await new Promise((r) => setTimeout(r, 200));
  assert.equal(failed.length, 1);
  assert.equal(failed[0].requestId, 5);
  assert.equal(typeof failed[0].error, "string");
});

test("a db request sent while Swift is unreachable fails at once", { timeout: 3000 }, async (t) => {
  const { bridge, server, connected } = await withBridge(t);
  const socket = await connected;
  server.close(); // no reconnect can succeed
  socket.destroy();
  await new Promise((r) => setTimeout(r, 50));
  const response = nextResponse(bridge);
  bridge.channel.send("db-query", { requestId: 9, sql: "SELECT 1" });
  const { requestId, error } = await response;
  assert.equal(requestId, 9);
  assert.equal(typeof error, "string");
});

test("reconnects, says hello again, then a request goes through", { timeout: 5000 }, async (t) => {
  const { bridge, connected, connection, receive } = await withBridge(t);
  const first = await connected;
  await receive(1);
  first.destroy();
  const second = await connection(2);
  const [, again] = await receive(2);
  assert.deepEqual(again, { event: "hello", payload: { secret: SECRET } });

  const response = nextResponse(bridge);
  bridge.channel.send("db-query", { requestId: 11, sql: "SELECT 1" });
  const [, , query] = await receive(3);
  assert.deepEqual(query, { event: "db-query", payload: { requestId: 11, sql: "SELECT 1" } });
  second.write(JSON.stringify({ event: "db-response", payload: { requestId: 11, result: [2] } }) + "\n");
  assert.deepEqual(await response, { requestId: 11, result: [2] });

  const logged = console.error.mock.calls.map((c) => c.arguments.join(" ")).join("\n");
  assert.ok(!logged.includes(SECRET), "the secret must never be logged");
  assert.ok(!logged.includes("SELECT"), "payloads must never be logged");
});
