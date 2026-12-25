// iOS stand-in for capacitor-nodejs's built-in `bridge` module (bundled under that name by
// scripts/bundle-backend.mjs --ios). Talks to Swift (ios/App/App/Bridge.swift) over loopback TCP.
//
// Wire format: one JSON object per line, `{"event": string, "payload": any}`.
// The first line is always `{"event":"hello","payload":{"secret":$STRAWVERSE_BRIDGE_SECRET}}`.
// `channel.send(event, payload)` writes `{event, payload}`; a line from Swift calls the
// listeners of `event` with `payload` as their only argument. All call sites (main.js, db.js)
// pass and receive exactly one argument, which is what capacitor-nodejs's args[0] was.
const net = require("net");
const { EventEmitter } = require("events");

const port = Number(process.env.STRAWVERSE_BRIDGE_PORT);
const secret = process.env.STRAWVERSE_BRIDGE_SECRET;
// Callers wrap require("bridge") in try/catch and run without a channel when it throws.
if (!port || !secret) throw new Error("STRAWVERSE_BRIDGE_PORT/SECRET not set");

const channel = new EventEmitter();
const socket = net.createConnection({ host: "127.0.0.1", port });

function write(event, payload) {
  // net.Socket buffers writes made while connecting, in order, so nothing sent early is lost.
  if (!socket.destroyed) socket.write(JSON.stringify({ event, payload }) + "\n");
}

channel.send = write;
write("hello", { secret });

let buffered = "";
socket.setEncoding("utf8");
socket.on("data", (chunk) => {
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
    // One tick per message, like capacitor-nodejs's emitWrapper: a throwing listener can't hold
    // up later lines. Skipping unheard events keeps an "error" event from throwing ERR_UNHANDLED_ERROR.
    setImmediate(() => {
      if (channel.listenerCount(message.event) > 0) channel.emit(message.event, message.payload);
    });
  }
});
socket.on("error", (e) => console.error("[bridge] socket error: " + e.message));
socket.on("close", () => console.error("[bridge] connection to Swift closed"));

module.exports = {
  channel,
  getDataPath: () => process.env.STRAWVERSE_DATA_DIR,
};
