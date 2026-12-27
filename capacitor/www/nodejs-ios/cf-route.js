// iOS only (main.js): which backend requests go through the app, and when a Cloudflare check is not asked again.
// Cloudflare ties a passed check to more than its cookie and user agent (the TLS/HTTP fingerprint of the client),
// so Node's own requests stay challenged after the check passed in the verification sheet. Requests to those hosts
// go through the app instead (CloudflareBypass.nativeRequest: Apple's network stack with the sheet's cookies).

// Hosts behind Cloudflare whatever the check: a label of the host, so i.animepahe.ru counts and kwikcdn.x doesn't
const PROTECTED = ["animepahe", "kwik"];
const NAMES = { animepahe: "AnimePahe", kwik: "Kwik" };

function hostOf(url) {
  try {
    const { protocol, hostname } = new URL(url);
    if (protocol !== "http:" && protocol !== "https:") return "";
    return hostname.toLowerCase().replace(/^www\./, "");
  } catch (_) {
    return "";
  }
}

function cookieHeader(headers) {
  if (!headers) return "";
  if (typeof headers.get === "function") return String(headers.get("cookie") || "");
  const key = Object.keys(headers).find((k) => k.toLowerCase() === "cookie");
  return key ? String(headers[key] || "") : "";
}

/**
 * "native" (through the app), "node" (Node's own HTTP), or null off iOS, where the platform's adapter decides as
 * before. A host takes the app when it is a protected one, or when its check passed in the sheet: the request
 * then carries that host's saved cf_clearance (proxyHeaders adds it). Streams, direct requests, background
 * downloads and a time with no page on the SSE bridge stay on Node.
 */
function iosRoute(config, { bridgeAttached, background }) {
  if (process.platform !== "ios") return null;
  if (config.responseType === "stream" || config.strawverseDirectHttp === true || background || !bridgeAttached)
    return "node";
  const host = hostOf(config.url);
  if (!host) return "node";
  if (host.split(".").some((label) => PROTECTED.includes(label))) return "native";
  return /(^|;)\s*cf_clearance=/.test(cookieHeader(config.headers)) ? "native" : "node";
}

/**
 * Per domain, when its check last passed in the sheet. A domain still challenged within `windowMs` of that gets
 * an error instead of a new sheet, which would only pass and close again.
 */
function createVerificationGuard({ windowMs = 60_000, now = Date.now } = {}) {
  const passedAt = new Map();
  const notified = new Set();
  return {
    passed(domain) {
      passedAt.set(domain, now());
      notified.delete(domain);
    },
    /** The error to fail with, or null when the sheet may open. `notify` is set on the first one per check. */
    stillBlocked(domain) {
      const at = passedAt.get(domain);
      if (at === undefined || now() - at >= windowMs) return null;
      const label = domain.split(".").find((l) => NAMES[l]);
      const error = new Error(
        `${label ? NAMES[label] : domain} is still blocked after verification. Try again in a minute.`,
      );
      error.code = "CF_STILL_BLOCKED";
      error.notify = !notified.has(domain);
      notified.add(domain);
      return error;
    },
  };
}

module.exports = { iosRoute, createVerificationGuard };
