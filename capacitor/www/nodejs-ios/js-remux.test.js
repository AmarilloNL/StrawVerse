const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const mb = require("mediabunny");

const { jsRemux, probeDuration, toWebVtt } = require(path.join(__dirname, "js-remux.js"));

const fx = (name) => path.join(__dirname, "..", "..", "test-fixtures", "js-remux", name);

function tmpDir(t) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "js-remux-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  return dir;
}

// Re-reads a file with Mediabunny: packet count, start and end per track.
async function read(file) {
  const input = new mb.Input({ source: new mb.FilePathSource(file), formats: mb.ALL_FORMATS });
  try {
    const tracks = [];
    for (const track of await input.getTracks()) {
      let packets = 0;
      for await (const _ of new mb.EncodedPacketSink(track).packets(undefined, undefined, { metadataOnly: true })) packets++;
      tracks.push({ type: track.type, packets, start: await track.getFirstTimestamp(), end: await track.computeDuration() });
    }
    const start = Math.min(...tracks.map((t) => t.start));
    const end = Math.max(...tracks.map((t) => t.end));
    const of = (type) => tracks.filter((t) => t.type === type);
    return { video: of("video"), audio: of("audio"), start, duration: end - start };
  } finally {
    input.dispose();
  }
}

// MP4 box walk: the handler type of every trak ("vide", "soun", "text").
function handlers(file) {
  const buf = fs.readFileSync(file);
  const boxes = (start, end) => {
    const out = [];
    for (let p = start; p + 8 <= end; ) {
      let size = buf.readUInt32BE(p);
      let header = 8;
      if (size === 1) [size, header] = [Number(buf.readBigUInt64BE(p + 8)), 16];
      else if (size === 0) size = end - p;
      out.push({ type: buf.toString("latin1", p + 4, p + 8), start: p + header, end: p + size });
      p += size;
    }
    return out;
  };
  const child = (box, type) => boxes(box.start, box.end).filter((b) => b.type === type);
  const moov = boxes(0, buf.length).find((b) => b.type === "moov");
  return child(moov, "trak").map((trak) => {
    const hdlr = child(child(trak, "mdia")[0], "hdlr")[0];
    return buf.toString("latin1", hdlr.start + 8, hdlr.start + 12);
  });
}

test("ts to mp4 keeps every packet", async (t) => {
  const outputPath = path.join(tmpDir(t), "out.mp4");
  const src = await read(fx("bbb-a.ts"));
  const result = await jsRemux({ videoInput: fx("bbb-a.ts"), outputPath });
  const out = await read(outputPath);
  assert.equal(out.video.length, 1);
  assert.equal(out.audio.length, 1);
  assert.equal(out.video[0].packets, src.video[0].packets);
  assert.equal(out.audio[0].packets, src.audio[0].packets);
  assert.ok(Math.abs(out.duration - src.duration) < 0.1, `${out.duration} vs ${src.duration}`);
  assert.ok(Math.abs(out.start) < 0.001, `starts at ${out.start}`);
  assert.equal(result.videoPackets, src.video[0].packets);
  assert.equal(result.audioPackets, src.audio[0].packets);
  assert.ok(Math.abs(result.durationSec - src.duration) < 0.1);
});

test("separate audio is muxed", async (t) => {
  const outputPath = path.join(tmpDir(t), "out.mp4");
  const v = await read(fx("bbb-video-only.ts"));
  const a = await read(fx("bbb-audio-only.ts"));
  assert.equal(v.audio.length, 0);
  assert.equal(a.video.length, 0);
  await jsRemux({ videoInput: fx("bbb-video-only.ts"), audioInput: fx("bbb-audio-only.ts"), outputPath });
  const out = await read(outputPath);
  assert.equal(out.video.length, 1);
  assert.equal(out.audio.length, 1);
  assert.equal(out.video[0].packets, v.video[0].packets);
  assert.equal(out.audio[0].packets, a.audio[0].packets);
});

test("fmp4 saved as .ts is detected and remuxed", async (t) => {
  const outputPath = path.join(tmpDir(t), "out.mp4");
  const src = await read(fx("bbb-fmp4.ts"));
  await jsRemux({ videoInput: fx("bbb-fmp4.ts"), outputPath });
  const out = await read(outputPath);
  assert.equal(out.video.length, 1);
  assert.equal(out.audio.length, 1);
  assert.equal(out.video[0].packets, src.video[0].packets);
  assert.equal(out.audio[0].packets, src.audio[0].packets);
  assert.ok(Math.abs(out.duration - src.duration) < 0.1);
});

test("discontinuity is normalised", async (t) => {
  const dir = tmpDir(t);
  const a = await read(fx("bbb-a.ts"));
  const b = await read(fx("bbb-b.ts"));
  const sum = a.duration + b.duration;
  // bbb-b is 30 s after bbb-a: forward jump in one order, backward jump in the other.
  for (const [name, parts] of [["forward", ["bbb-a.ts", "bbb-b.ts"]], ["backward", ["bbb-b.ts", "bbb-a.ts"]]]) {
    const joined = path.join(dir, `${name}.ts`);
    fs.writeFileSync(joined, Buffer.concat(parts.map((p) => fs.readFileSync(fx(p)))));
    const outputPath = path.join(dir, `${name}.mp4`);
    await jsRemux({ videoInput: joined, outputPath });
    const out = await read(outputPath);
    assert.ok(Math.abs(out.duration - sum) < 0.5, `${name}: ${out.duration} vs ${sum}`);
    assert.equal(out.video[0].packets, a.video[0].packets + b.video[0].packets);
    assert.equal(out.audio[0].packets, a.audio[0].packets + b.audio[0].packets);
    // A/V stay aligned after the splice: both tracks end within 0.1 s of each other, as in the source chunks.
    assert.ok(Math.abs(out.video[0].end - out.audio[0].end) < 0.1, `${name}: ends ${out.video[0].end} / ${out.audio[0].end}`);
  }
});

test("srt and vtt subtitles are muxed as webvtt", async (t) => {
  const outputPath = path.join(tmpDir(t), "out.mp4");
  const subtitles = [
    { path: fx("sample.srt"), lang: "eng" },
    { path: fx("sample.vtt"), lang: "jpn", title: "Signs" },
    { path: fx("sample.ass"), lang: "en" },
  ];
  await jsRemux({ videoInput: fx("bbb-a.ts"), subtitles, outputPath });
  assert.deepEqual(handlers(outputPath).sort(), ["soun", "text", "text", "text", "vide"]);
  const bytes = fs.readFileSync(outputPath).toString("utf8");
  for (const text of ["Hello from <i>SRT</i>", "Hello from VTT", "Hello from ASS\nSecond row"]) {
    assert.ok(bytes.includes(text), `cue text missing: ${text}`);
  }
  assert.ok(bytes.includes("wvtt"));
});

test("subtitle text converts to webvtt", () => {
  assert.equal(
    toWebVtt(fs.readFileSync(fx("sample.srt"), "utf8")),
    "WEBVTT\n\n1\n00:00:01.000 --> 00:00:02.500\nHello from <i>SRT</i>\n\n2\n00:00:03.000 --> 00:00:04.000\nSecond SRT line\n",
  );
  assert.equal(
    toWebVtt(fs.readFileSync(fx("sample.ass"), "utf8")),
    "WEBVTT\n\n00:00:01.000 --> 00:00:02.500\nHello from ASS\nSecond row\n\n00:00:03.000 --> 00:00:04.000\nLater line, with a comma\n",
  );
  const vtt = fs.readFileSync(fx("sample.vtt"), "utf8");
  assert.equal(toWebVtt(vtt), vtt);
  assert.equal(toWebVtt("garbage"), null);
});

test("abort stops and leaves no output file", async (t) => {
  const dir = tmpDir(t);
  const outputPath = path.join(dir, "out.mp4");
  const controller = new AbortController();
  await assert.rejects(
    jsRemux({ videoInput: fx("bbb-a.ts"), outputPath, signal: controller.signal, onProgress: () => controller.abort() }),
    (err) => err.code === "ABORTED",
  );
  assert.equal(fs.existsSync(outputPath), false);

  const early = new AbortController();
  early.abort();
  await assert.rejects(jsRemux({ videoInput: fx("bbb-a.ts"), outputPath, signal: early.signal }), (err) => err.code === "ABORTED");
  assert.equal(fs.existsSync(outputPath), false);
});

test("progress reaches 100", async (t) => {
  const outputPath = path.join(tmpDir(t), "out.mp4");
  const seen = [];
  await jsRemux({ videoInput: fx("bbb-a.ts"), outputPath, onProgress: (p) => seen.push(p) });
  assert.ok(seen.length > 2, `only ${seen.length} updates`);
  const percents = seen.map((p) => p.percent);
  assert.deepEqual(percents, [...percents].sort((x, y) => x - y));
  assert.equal(percents.at(-1), 100);
  assert.equal(seen.at(-1).end, true);
  assert.ok(percents.slice(0, -1).every((p) => p >= 0 && p <= 99));
});

test("garbage input throws", async (t) => {
  const dir = tmpDir(t);
  const garbage = path.join(dir, "garbage.ts");
  fs.writeFileSync(garbage, Buffer.from(Array.from({ length: 65536 }, (_, i) => (i * 7919) % 251)));
  const outputPath = path.join(dir, "out.mp4");
  await assert.rejects(jsRemux({ videoInput: garbage, outputPath }), (err) => err instanceof Error && err.code !== "ABORTED" && err.message.length > 0);
  assert.equal(fs.existsSync(outputPath), false);
  await assert.rejects(jsRemux({ videoInput: fx("sample.vtt"), outputPath }), (err) => err.code !== "ABORTED");
});

test("probeDuration", async () => {
  assert.ok(Math.abs((await probeDuration(fx("bbb-a.ts"))) - 10.03) < 0.05);
  assert.equal(await probeDuration(fx("sample.srt")), null);
  assert.equal(await probeDuration(fx("missing.ts")), null);
});
