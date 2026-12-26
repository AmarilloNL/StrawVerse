// iOS only (main.js): keeps Express listening on its port. iOS may reclaim the sockets of a
// suspended app (Apple TN2277), and Node can't restart in-process, so the server listens again:
// - when it closes or errors after it was listening (a failed accept on a reclaimed socket);
// - when, after the event loop stalled (the app was suspended), the port no longer answers.
// An error before the first 'listening' is left alone: that is a boot error.
const net = require("net");

function keepListening(
  server,
  listen,
  { port, retryMs = 1000, tickMs = 1000, suspendedMs = 5000, log = console.log } = {},
) {
  let current = server;
  let timer = null;

  function relisten(why) {
    if (timer) return;
    log(`[ios] Express listener ${why}, listening again in ${retryMs} ms`);
    // Closed at once: a reclaimed listener can emit accept errors in a loop until it is closed.
    current.close();
    timer = setTimeout(() => {
      timer = null;
      current = watch(listen());
      current.once("listening", () => log(`[ios] Express listening again on port ${port}`));
    }, retryMs);
  }

  function watch(s) {
    s.on("error", (e) => s === current && relisten(`error ${e.code || e.message}`));
    s.on("close", () => s === current && relisten("closed"));
    return s;
  }

  if (server.listening) watch(server);
  else server.once("listening", () => watch(server));

  function check() {
    const s = current;
    if (timer || !s.listening) return;
    const probe = net.connect({ port, host: "127.0.0.1" });
    probe.setTimeout(2000, () => probe.destroy(Object.assign(new Error("timed out"), { code: "ETIMEDOUT" })));
    probe.on("connect", () => probe.destroy());
    probe.on("error", (e) => s === current && relisten(`not answering (${e.code || e.message})`));
  }

  let last = Date.now();
  setInterval(() => {
    const now = Date.now();
    if (now - last > suspendedMs) {
      log(`[ios] event loop stalled for ${Math.round((now - last) / 1000)} s, checking the Express listener`);
      check();
    }
    last = now;
  }, tickMs).unref();

  return { check };
}

module.exports = { keepListening };
