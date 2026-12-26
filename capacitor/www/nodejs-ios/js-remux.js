"use strict";
// iOS only: nodejs-mobile is jitless (no WebAssembly, no child_process), so ffmpeg can't remux there.
// This copies packets into MP4 with Mediabunny, with the same track mapping as backend/utils/ffmpeg/remux.js.
const fs = require("node:fs");
const path = require("node:path");
const mb = require("mediabunny");

// A key packet that goes backwards, or jumps forward by more than this, starts a new splice.
const JUMP_SEC = 10;

// Downloads carry ISO 639-1 codes; MP4 wants ISO 639-2. Anything else becomes "und".
const LANG3 = {
  ar: "ara", de: "deu", en: "eng", es: "spa", fr: "fra", hi: "hin", id: "ind", it: "ita", ja: "jpn", ko: "kor",
  ms: "msa", nl: "nld", pl: "pol", pt: "por", ru: "rus", th: "tha", tr: "tur", vi: "vie", zh: "zho",
};
const lang3 = (lang) => {
  const code = String(lang || "").toLowerCase();
  return /^[a-z]{3}$/.test(code) ? code : LANG3[code] || "und";
};

function abortError() {
  const err = new Error("Remux aborted");
  err.code = "ABORTED";
  return err;
}

const openInput = (file) => new mb.Input({ source: new mb.FilePathSource(file), formats: mb.ALL_FORMATS });

async function avTracks(input) {
  return (await input.getTracks()).filter((t) => t.type === "video" || t.type === "audio");
}

async function span(tracks) {
  let start = Infinity;
  let end = -Infinity;
  for (const t of tracks) {
    start = Math.min(start, await t.getFirstTimestamp());
    end = Math.max(end, await t.computeDuration());
  }
  return { start, end };
}

async function probeDuration(inputPath) {
  let input = null;
  try {
    input = openInput(inputPath);
    const { start, end } = await span(await avTracks(input));
    return end > start ? end - start : null;
  } catch {
    return null;
  } finally {
    input?.dispose();
  }
}

const vttTime = (ms) =>
  [Math.floor(ms / 3600000), Math.floor(ms / 60000) % 60, Math.floor(ms / 1000) % 60]
    .map((n) => String(n).padStart(2, "0"))
    .join(":") + "." + String(ms % 1000).padStart(3, "0");

function assTime(value) {
  const m = /^\s*(\d+):(\d{2}):(\d{2})[.:](\d{1,3})\s*$/.exec(value || "");
  return m ? ((+m[1] * 60 + +m[2]) * 60 + +m[3]) * 1000 + +(m[4] + "00").slice(0, 3) : null;
}

// ASS dialogue lines to WebVTT cues; styling and positioning are dropped.
function assToVtt(text) {
  let fields = null;
  let inEvents = false;
  const cues = [];
  for (const line of text.split("\n")) {
    if (/^\[.*\]\s*$/.test(line)) {
      inEvents = /^\[events\]/i.test(line);
      continue;
    }
    const m = inEvents && /^(format|dialogue):\s*(.*)$/i.exec(line);
    if (!m) continue;
    if (m[1].toLowerCase() === "format") {
      fields = m[2].split(",").map((f) => f.trim().toLowerCase());
      continue;
    }
    if (!fields) continue;
    const parts = m[2].split(",");
    const raw = parts.slice(fields.length - 1).join(","); // Text is the last field and may hold commas
    if (/\\p[1-9]/.test(raw)) continue; // vector drawing, not dialogue
    const cue = raw
      .replace(/\{[^}]*\}/g, "")
      .replace(/\\h/g, " ")
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .split(/\\[Nn]/)
      .map((s) => s.trim())
      .filter(Boolean)
      .join("\n");
    const start = assTime(parts[fields.indexOf("start")]);
    const end = assTime(parts[fields.indexOf("end")]);
    if (cue && start !== null && end > start) cues.push({ start, end, cue });
  }
  if (!fields) return null;
  cues.sort((a, b) => a.start - b.start);
  return "WEBVTT\n\n" + cues.map((c) => `${vttTime(c.start)} --> ${vttTime(c.end)}\n${c.cue}`).join("\n\n") + "\n";
}

// WebVTT, SRT or ASS text to WebVTT (the only subtitle codec Mediabunny writes); null if none of them.
function toWebVtt(text) {
  const s = text.replace(/^\uFEFF/, "").replace(/\r\n?/g, "\n");
  if (/^WEBVTT/.test(s)) return s;
  if (/^\[events\]/im.test(s)) return assToVtt(s);
  if (/\d+:\d{2}:\d{2},\d{3}\s*-->/.test(s)) return "WEBVTT\n\n" + s.replace(/(\d+:\d{2}:\d{2}),(\d{3})/g, "$1.$2").trim() + "\n";
  return null;
}

// Per track: a key packet earlier than any packet before it, or more than JUMP_SEC after the previous end, is
// splice k. The first track to reach splice k picks the shift that makes it continue at its previous end; the
// other tracks reuse that shift so audio and video stay aligned, moving later only if it would overlap their own
// previous packet (the muxer refuses that).
// Around a splice Mediabunny reports a duration of the whole gap or of 0, so such durations reuse the previous one.
function shifter(splices, initialOffset) {
  let offset = initialOffset;
  let k = 0;
  let maxTs = -Infinity;
  let maxEnd = -Infinity;
  let lastDuration = 0;
  return (packet) => {
    const duration = packet.duration > 0 && packet.duration <= JUMP_SEC ? packet.duration : lastDuration;
    lastDuration = duration;
    let ts = packet.timestamp + offset;
    if (packet.type === "key" && maxEnd > -Infinity && (ts < maxTs || ts - maxEnd > JUMP_SEC)) {
      if (splices[k] === undefined) splices[k] = maxEnd - ts;
      const delta = Math.max(splices[k++], maxEnd - ts);
      offset += delta;
      ts += delta;
    }
    maxTs = Math.max(maxTs, ts);
    maxEnd = Math.max(maxEnd, ts + duration);
    return { timestamp: ts, duration };
  };
}

async function jsRemux({ videoInput, audioInput = null, subtitles = [], outputPath, signal = null, onProgress = null }) {
  if (signal?.aborted) throw abortError();
  const inputs = [];
  let output = null;
  let touched = false;
  try {
    // As remux.js maps it: -map 0:v -map 0:a?, or -map 0:v -map 1:a:0 with a separate audio file.
    inputs.push(openInput(videoInput));
    const mainTracks = await avTracks(inputs[0]);
    const groups = [audioInput ? mainTracks.filter((t) => t.type === "video") : mainTracks];
    if (!mainTracks.some((t) => t.type === "video")) throw new Error("No video track in the input");
    if (audioInput) {
      inputs.push(openInput(audioInput));
      const audio = (await avTracks(inputs[1])).find((t) => t.type === "audio");
      if (!audio) throw new Error("No audio track in the audio input");
      groups.push([audio]);
    }

    const subs = [];
    for (const sub of subtitles) {
      const vtt = toWebVtt(await fs.promises.readFile(sub.path, "utf8"));
      if (vtt === null) throw new Error(`Unsupported subtitle format (${path.extname(sub.path) || "no extension"})`);
      subs.push({ sub, vtt });
    }

    output = new mb.Output({ format: new mb.Mp4OutputFormat(), target: new mb.FilePathTarget(outputPath) });
    const copies = [];
    let total = 0;
    for (const tracks of groups) {
      // Each input starts at 0, like ffmpeg without -copyts.
      const { start, end } = await span(tracks);
      total = Math.max(total, end - start);
      for (const track of tracks) {
        const isVideo = track.type === "video";
        const source = isVideo ? new mb.EncodedVideoPacketSource(track.codec) : new mb.EncodedAudioPacketSource(track.codec);
        const meta = { languageCode: lang3(track.languageCode) };
        if (isVideo) output.addVideoTrack(source, meta);
        else output.addAudioTrack(source, meta);
        copies.push({ track, source, start });
      }
    }
    const subSources = subs.map(({ sub, vtt }) => {
      const source = new mb.TextSubtitleSource("webvtt");
      output.addSubtitleTrack(source, { languageCode: lang3(sub.lang), ...(sub.title ? { name: String(sub.title) } : {}) });
      return { source, vtt };
    });

    touched = true;
    await output.start();
    for (const { source, vtt } of subSources) {
      await source.add(vtt);
      source.close();
    }

    let lastPercent;
    const report = (outTimeSec, end) => {
      if (typeof onProgress !== "function") return;
      const percent = end ? 100 : total > 0 ? Math.max(0, Math.min(99, Math.floor((outTimeSec / total) * 100))) : null;
      if (percent === lastPercent) return;
      lastPercent = percent;
      try {
        onProgress({ percent, outTimeSec, speed: null, bitrate: null, end });
      } catch {}
    };

    const splices = [];
    let videoPackets = 0;
    let audioPackets = 0;
    let durationSec = 0;
    await Promise.all(
      copies.map(async (copy) => {
        const shift = shifter(splices, -copy.start);
        const decoderConfig = await copy.track.getDecoderConfig();
        let first = true;
        for await (const packet of new mb.EncodedPacketSink(copy.track).packets()) {
          if (signal?.aborted) throw abortError();
          if (first && packet.type !== "key") continue; // the muxer needs a key packet first; these can't be decoded
          const { timestamp, duration } = shift(packet);
          await copy.source.add(packet.clone({ timestamp, duration }), first ? { decoderConfig } : undefined);
          first = false;
          if (copy.track.type === "video") videoPackets++;
          else audioPackets++;
          durationSec = Math.max(durationSec, timestamp + duration);
          if (copy === copies[0]) report(timestamp, false);
        }
        copy.source.close();
      }),
    );
    if (signal?.aborted) throw abortError();
    await output.finalize();
    report(durationSec, true);
    return { durationSec, videoPackets, audioPackets };
  } catch (err) {
    if (output) await output.cancel().catch(() => {});
    if (touched) await fs.promises.rm(outputPath, { force: true }).catch(() => {});
    throw signal?.aborted ? abortError() : err;
  } finally {
    for (const input of inputs) input.dispose();
  }
}

module.exports = { jsRemux, probeDuration, toWebVtt };
