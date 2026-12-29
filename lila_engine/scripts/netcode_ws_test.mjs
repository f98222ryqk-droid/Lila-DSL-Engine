// C8b WebSocket transport test (Node + headless Chromium).
//
// Starts a minimal RFC 6455 WebSocket server on 127.0.0.1 and checks that
// web/netcode_ws.js (the browser transport helper) exchanges framed LC8N
// packets with it byte-for-byte. Runs the same exchange from Node 24's
// global WebSocket and, when Playwright is available, from a real Chromium
// page. Also checks a malformed frame (bad checksum) is reported and the
// stream recovers on the next good frame.
//
// Usage: node scripts/netcode_ws_test.mjs [--no-browser]
import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import crypto from "node:crypto";
import { createRequire } from "node:module";
import { fileURLToPath } from "node:url";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(HERE, "..");
const WEB = path.join(ROOT, "web");
const { FrameDecoder, encodeFrame, NetcodeWs } = await import(urlHref(path.join(WEB, "netcode_ws.js")));

function urlHref(p) {
  return "file://" + p;
}
function toHex(u8) {
  return Array.from(u8).map((b) => b.toString(16).padStart(2, "0")).join("");
}
function fromHex(h) {
  return Uint8Array.from(h.match(/../g).map((x) => parseInt(x, 16)));
}

let PASS = 0;
let FAIL = 0;
function ok(msg) { PASS++; console.log("PASS: " + msg); }
function bad(msg) { FAIL++; console.log("FAIL: " + msg); }

// ---------------- fixed wire vector (matches netcode_frame.zig) ----------------
// PKT_JOIN, version 1, kind 1, sender 1, recipient 0, tick 9, empty payload.
const JOIN_PKT = fromHex("4c43384e010001010000000009000000");
const JOIN_FRAME = fromHex("10004978" + "4c43384e010001010000000009000000");
// PKT_INPUT, version 1, kind 2, sender 1, recipient 0, tick 7, payload 01..08.
const INPUT_PKT = fromHex("4c43384e0100020100000800070000000102030405060708");
const INPUT_FRAME = fromHex("180048c0" + "4c43384e0100020100000800070000000102030405060708");

function replyFor(payload) {
  const out = payload.slice();
  if (out.length >= 16) {
    out[6] = 4; // PKT_SNAPSHOT
    out[7] = 0; // authority
    out[8] = 1; // client endpoint 1
  }
  return out;
}

// ---------------- framing checks ----------------
{
  const got = encodeFrame(JOIN_PKT);
  if (toHex(got) === toHex(JOIN_FRAME)) ok("encodeFrame JOIN vector matches Zig framing (checksum 0x7849)");
  else bad("encodeFrame JOIN vector: got " + toHex(got) + " want " + toHex(JOIN_FRAME));

  const got2 = encodeFrame(INPUT_PKT);
  if (toHex(got2) === toHex(INPUT_FRAME)) ok("encodeFrame INPUT vector matches Zig framing (checksum 0xc048)");
  else bad("encodeFrame INPUT vector: got " + toHex(got2));

  const dec = new FrameDecoder();
  dec.feed(INPUT_FRAME.slice(0, 2));
  const p1 = dec.next();
  if (p1 === null) ok("decoder waits for a partial frame");
  else bad("decoder returned a frame from a partial header");
  dec.feed(INPUT_FRAME.slice(2));
  const p2 = dec.next();
  if (p2 !== null && toHex(p2) === toHex(INPUT_PKT)) ok("decoder reassembles a split frame");
  else bad("decoder split frame mismatch");

  const d2 = new FrameDecoder();
  const badFrame = INPUT_FRAME.slice();
  badFrame[2] ^= 0xff;
  d2.feed(badFrame);
  let threw = false;
  try { d2.next(); } catch (e) { threw = e.code === -33; }
  if (threw) ok("decoder rejects a bad checksum with code -33");
  else bad("decoder did not reject bad checksum");
  d2.feed(INPUT_FRAME);
  const p3 = d2.next();
  if (p3 !== null && toHex(p3) === toHex(INPUT_PKT)) ok("decoder recovers with the next good frame");
  else bad("decoder did not recover after bad checksum");

  let threwEmpty = false;
  try { encodeFrame(new Uint8Array(0)); } catch (e) { threwEmpty = true; }
  if (threwEmpty) ok("encodeFrame rejects an empty payload");
  else bad("encodeFrame accepted an empty payload");
}

// ---------------- minimal RFC 6455 WebSocket server ----------------
function wsAccept(key) {
  return crypto.createHash("sha1").update(key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest("base64");
}
function serverFrame(opcode, payload) {
  const len = payload.length;
  let head;
  if (len < 126) {
    head = Buffer.from([0x80 | opcode, len]);
  } else if (len < 65536) {
    head = Buffer.alloc(4);
    head[0] = 0x80 | opcode;
    head[1] = 126;
    head.writeUInt16BE(len, 2);
  } else {
    head = Buffer.alloc(10);
    head[0] = 0x80 | opcode;
    head[1] = 127;
    head.writeUInt32BE(Math.floor(len / 0x100000000), 2);
    head.writeUInt32BE(len >>> 0, 6);
  }
  return Buffer.concat([head, Buffer.from(payload)]);
}

const stats = { connections: 0, packets: 0, badPackets: 0, replies: 0, corruptSent: 0 };
const server = http.createServer((req, res) => {
  if (req.url === "/netcode_ws.js") {
    res.writeHead(200, { "content-type": "text/javascript" });
    res.end(fs.readFileSync(path.join(WEB, "netcode_ws.js")));
    return;
  }
  if (req.url === "/page.html") {
    res.writeHead(200, { "content-type": "text/html" });
    res.end(`<!doctype html><meta charset="utf-8"><title>C8b WS</title>
<script type="module">
import { NetcodeWs, encodeFrame } from "/netcode_ws.js";
const toHex = (u8) => Array.from(u8).map((b) => b.toString(16).padStart(2, "0")).join("");
try {
  const net = new NetcodeWs();
  let errs = 0;
  net.onError(() => { errs++; });
  await net.connect("ws://127.0.0.1:" + location.port + "/");
  const got = [];
  net.onFrame((p) => { got.push(toHex(p)); });
  const input = Uint8Array.from([${Array.from(INPUT_PKT).join(",")}]);
  net.send(input);
  const waitFor = async (n) => {
    const deadline = Date.now() + 5000;
    while (got.length < n && Date.now() < deadline) await new Promise((r) => setTimeout(r, 10));
  };
  await waitFor(1);
  const bad = input.slice();
  bad[bad.length - 1] = 0xEE;
  net.send(bad);
  await waitFor(2);
  net.close();
  window.__wsResult = { first: got[0] || "", second: got[1] || "", errs, netErrors: net.errors, checksumErrors: net.dec.checksumErrors, frames: net.dec.frames };
} catch (e) {
  window.__wsResult = { error: String(e && e.stack || e) };
}
</script>`);
    return;
  }
  res.writeHead(404);
  res.end("not found");
});

server.on("upgrade", (req, socket) => {
  const key = req.headers["sec-websocket-key"];
  const accept = wsAccept(key);
  socket.write(
    "HTTP/1.1 101 Switching Protocols\r\n" +
      "Upgrade: websocket\r\n" +
      "Connection: Upgrade\r\n" +
      "Sec-WebSocket-Accept: " + accept + "\r\n\r\n"
  );
  stats.connections++;
  let buf = Buffer.alloc(0);
  const decoder = new FrameDecoder();
  const sendReply = (payload, corrupt) => {
    if (corrupt) {
      const cf = Buffer.from(encodeFrame(payload));
      cf[2] ^= 0xff;
      socket.write(serverFrame(2, cf));
      stats.corruptSent++;
    }
    const reply = replyFor(payload);
    socket.write(serverFrame(2, Buffer.from(encodeFrame(reply))));
    stats.replies++;
  };
  socket.on("data", (chunk) => {
    buf = Buffer.concat([buf, chunk]);
    for (;;) {
      if (buf.length < 2) break;
      const opcode = buf[0] & 0x0f;
      const masked = (buf[1] & 0x80) !== 0;
      let len = buf[1] & 0x7f;
      let off = 2;
      if (len === 126) {
        if (buf.length < 4) break;
        len = buf.readUInt16BE(2);
        off = 4;
      } else if (len === 127) {
        if (buf.length < 10) break;
        len = buf.readUInt32BE(6);
        off = 10;
      }
      const maskLen = masked ? 4 : 0;
      if (buf.length < off + maskLen + len) break;
      const data = Buffer.from(buf.subarray(off + maskLen, off + maskLen + len));
      if (masked) {
        const mask = buf.subarray(off, off + 4);
        for (let i = 0; i < data.length; i++) data[i] ^= mask[i % 4];
      }
      buf = buf.subarray(off + maskLen + len);
      if (opcode === 8) { socket.end(); return; }
      if (opcode === 9) { socket.write(serverFrame(10, data)); continue; }
      if (opcode !== 2) continue;
      try {
        decoder.feed(new Uint8Array(data));
        for (;;) {
          const payload = decoder.next();
          if (payload === null) break;
          if (payload.length < 16 || payload[0] !== 0x4c || payload[1] !== 0x43 || payload[2] !== 0x38 || payload[3] !== 0x4e) {
            stats.badPackets++;
            continue;
          }
          stats.packets++;
          sendReply(payload, payload[payload.length - 1] === 0xEE);
        }
      } catch (e) {
        stats.badPackets++;
      }
    }
  });
  socket.on("error", () => {});
});

await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
const port = server.address().port;

// ---------------- Node 24 WebSocket client ----------------
async function nodeExchange() {
  const net = new NetcodeWs();
  let errs = 0;
  net.onError(() => { errs++; });
  await net.connect("ws://127.0.0.1:" + port + "/");
  const got = [];
  net.onFrame((p) => got.push(toHex(p)));
  net.send(INPUT_PKT);
  await waitFor(() => got.length >= 1);
  if (got[0] === toHex(replyFor(INPUT_PKT))) ok("Node WebSocket: framed INPUT packet, framed SNAPSHOT reply is byte-identical");
  else bad("Node WebSocket reply mismatch: " + got[0]);
  const badPkt = INPUT_PKT.slice();
  badPkt[badPkt.length - 1] = 0xee;
  net.send(badPkt);
  await waitFor(() => got.length >= 2);
  if (errs === 1 && got[1] === toHex(replyFor(badPkt))) ok("Node WebSocket: bad-checksum frame reported once, next good frame delivered");
  else bad("Node WebSocket error path: errs=" + errs + " second=" + got[1]);
  net.close();

  // wrong-size / malformed packet to the server is counted, stream continues
  const net2 = new NetcodeWs();
  await net2.connect("ws://127.0.0.1:" + port + "/");
  net2.send(Uint8Array.from([1, 2, 3, 4]));
  await new Promise((r) => setTimeout(r, 60));
  net2.close();
  return { errs };
}

function waitFor(cond, ms = 5000) {
  return new Promise((resolve) => {
    const deadline = Date.now() + ms;
    const tick = () => {
      if (cond() || Date.now() > deadline) resolve();
      else setTimeout(tick, 10);
    };
    tick();
  });
}

const nodeRes = await nodeExchange();

// ---------------- Chromium page leg ----------------
let browserLeg = "skipped";
const wantBrowser = !process.argv.includes("--no-browser");
if (wantBrowser) {
  const require = createRequire(import.meta.url);
  const candidates = [
    process.env.LILA_PLAYWRIGHT_DIR,
    ...(process.env.NODE_PATH || "").split(path.delimiter),
    path.join(ROOT, "build", "playwright"),
  ].filter(Boolean);
  let chromium = null;
  for (const d of candidates) {
    for (const cand of [path.join(d, "node_modules", "playwright"), path.join(d, "playwright"), d]) {
      try {
        ({ chromium } = require(cand));
        break;
      } catch (_) {}
    }
    if (chromium) break;
  }
  if (!chromium) {
    bad("Chromium leg: Playwright could not be loaded");
  } else {
    let browser = null;
    try {
      browser = await chromium.launch({ headless: true, args: ["--no-sandbox", "--disable-dev-shm-usage"] });
      const page = await browser.newPage();
      const pageErrors = [];
      page.on("pageerror", (e) => pageErrors.push(String(e)));
      await page.goto("http://127.0.0.1:" + port + "/page.html", { waitUntil: "load" });
      await page.waitForFunction(() => window.__wsResult !== undefined, null, { timeout: 12000 });
      const res = await page.evaluate(() => window.__wsResult);
      const badPkt = INPUT_PKT.slice();
      badPkt[badPkt.length - 1] = 0xee;
      if (res && res.error) {
        bad("Chromium page error: " + res.error);
      } else if (pageErrors.length) {
        bad("Chromium page rejected: " + pageErrors.join("; "));
      } else if (
        res &&
        res.first === toHex(replyFor(INPUT_PKT)) &&
        res.second === toHex(replyFor(badPkt)) &&
        res.errs === 1 &&
        res.checksumErrors === 1
      ) {
        ok("Chromium WebSocket: framed INPUT/SNAPSHOT exchange byte-identical, bad-checksum reported once, recovered");
        browserLeg = "passed";
      } else {
        bad("Chromium WebSocket result mismatch: " + JSON.stringify(res));
      }
    } catch (e) {
      bad("Chromium leg failed: " + String(e && e.message || e));
    } finally {
      if (browser) await browser.close().catch(() => {});
    }
  }
}

server.close();
console.log("WS ok=" + PASS + " total=" + (PASS + FAIL) + " browser=" + browserLeg + " nodeErrors=" + nodeRes.errs + " serverPackets=" + stats.packets + " serverReplies=" + stats.replies);
if (FAIL !== 0) process.exit(1);
