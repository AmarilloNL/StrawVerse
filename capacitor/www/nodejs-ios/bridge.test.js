const test = require("node:test");
const assert = require("node:assert/strict");
const net = require("node:net");
const path = require("node:path");

const SHIM = path.join(__dirname, "bridge.js");
const SECRET = "ab".repeat(32);

// The shim logs each socket close; every test closes its fake server, so keep the output clean.
test.mock.method(console, "error", () => {});

// Starts a fake Swift side on a random loopback port and loads a fresh copy of the shim against it.
async function withBridge(t) {
  const lines = [];
  const waiters = [];
  let client;
  let buffered = "";
  const server = net.createServer();
  const connected = new Promise((resolve) => {
    server.on("connection", (socket) => {
      client = socket;
      socket.setEncoding("utf8");
      socket.on("data", (chunk) => {
        buffered += chunk;
        let i;
        while ((i = buffered.indexOf("\n")) !== -1) {
          lines.push(JSON.parse(buffered.slice(0, i)));
          buffered = buffered.slice(i + 1);
          waiters.splice(0).forEach((w) => w());
        }
      });
      resolve(socket);
    });
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  t.after(() => {
    client?.destroy();
    server.close();
  });

  process.env.STRAWVERSE_BRIDGE_PORT = String(server.address().port);
  process.env.STRAWVERSE_BRIDGE_SECRET = SECRET;
  delete require.cache[SHIM];
  const bridge = require(SHIM);

  const receive = async (count) => {
    while (lines.length < count) await new Promise((r) => waiters.push(r));
    return lines.slice(0, count);
  };
  return { bridge, connected, receive };
}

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
