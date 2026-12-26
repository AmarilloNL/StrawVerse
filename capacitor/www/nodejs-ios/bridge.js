// iOS stand-in for capacitor-nodejs's built-in `bridge` module (bundled under that name by
// scripts/bundle-backend.mjs --ios). Talks to Swift (ios/App/App/Bridge.swift) over loopback TCP.
//
// Wire format: one JSON object per line, `{"event": string, "payload": any}`.
// The first line is always `{"event":"hello","payload":{"secret":$STRAWVERSE_BRIDGE_SECRET}}`.
// `channel.send(event, payload)` writes `{event, payload}`; a line from Swift calls the
// listeners of `event` with `payload` as their only argument. All call sites (main.js, db.js)
// pass and receive exactly one argument, which is what capacitor-nodejs's args[0] was.
// A lost connection is opened again (with a new hello) after 100 ms, doubling up to 2 s.
const net = require("net");
const { EventEmitter } = require("events");

const port = Number(process.env.STRAWVERSE_BRIDGE_PORT);
const secret = process.env.STRAWVERSE_BRIDGE_SECRET;
// Callers wrap require("bridge") in try/catch and run without a channel when it throws.
if (!port || !secret) throw new Error("STRAWVERSE_BRIDGE_PORT/SECRET not set");

const channel = new EventEmitter();
let socket = null; // null between a lost connection and the next attempt
// requestIds of db-* requests written on the current connection and not answered yet
let inFlight = new Set();
let retryMs = 100;

// iOS may take the sockets of a suspended app. Callers get an error at once instead of
// db.js's 30 s timeout; a request sent while there is no connection fails the same way.
function fail(requestIds) {
  for (const requestId of requestIds) {
    setImmediate(() =>
      channel.emit("db-response", { requestId, error: "Lost the connection to the database bridge" }),
    );
  }
}

function write(event, payload) {
  const requestId = event.startsWith("db-") ? payload?.requestId : undefined;
  if (!socket) {
    if (requestId !== undefined) fail([requestId]);
    return;
  }
  // net.Socket buffers writes made while connecting, in order, so nothing sent early is lost.
  socket.write(JSON.stringify({ event, payload }) + "\n");
  if (requestId !== undefined) inFlight.add(requestId);
}

channel.send = write;

function connect() {
  const s = net.createConnection({ host: "127.0.0.1", port });
  socket = s;
  write("hello", { secret });

  let buffered = "";
  s.setEncoding("utf8");
  s.on("data", (chunk) => {
    retryMs = 100;
    buffered += chunk;
    let i;
    while ((i = buffered.indexOf("\n")) !== -1) {
      const line = buffered.slice(0, i);
      buffered = buffered.slice(i + 1);
      let message;
      try {
        message = JSON.parse(line);
      } catch (_) {
        console.error("[bridge] dropped a line that is not JSON");
        continue;
      }
      if (!message || typeof message.event !== "string") {
        console.error("[bridge] dropped a line that is not an event");
        continue;
      }
      if (message.event === "db-response") inFlight.delete(message.payload?.requestId);
      // One tick per message, like capacitor-nodejs's emitWrapper: a throwing listener can't hold
      // up later lines. Skipping unheard events keeps an "error" event from throwing ERR_UNHANDLED_ERROR.
      setImmediate(() => {
        if (channel.listenerCount(message.event) > 0) channel.emit(message.event, message.payload);
      });
    }
  });
  s.on("error", (e) => console.error("[bridge] socket error: " + e.message));
  s.on("close", () => {
    console.error(`[bridge] connection to Swift closed, reconnecting in ${retryMs} ms`);
    socket = null;
    fail(inFlight);
    inFlight = new Set();
    // Unref'd: a retry alone doesn't keep Node running (Express and db.js timers do in the app).
    setTimeout(connect, retryMs).unref();
    retryMs = Math.min(retryMs * 2, 2000);
  });
}

connect();

module.exports = {
  channel,
  getDataPath: () => process.env.STRAWVERSE_DATA_DIR,
};
