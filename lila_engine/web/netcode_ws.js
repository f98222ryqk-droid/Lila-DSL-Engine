// C8b browser WebSocket transport helper for the Lila netcode.
//
// Mirrors `runtime/src/netcode_frame.zig`: one binary WebSocket message is one
// frame: payload_len u16 LE | checksum u16 LE | payload ("LC8N" packet).
// The module has no DOM or Node dependency at import time; it works in a
// browser (WebSocket API) and in Node 24 (global WebSocket).
//
// Usage in a game page:
//   import { NetcodeWs, encodeFrame, FrameDecoder } from "./netcode_ws.js";
//   const net = new NetcodeWs();
//   await net.connect("ws://localhost:8080/");
//   net.onFrame((payload) => { /* feed payload to the Wasm netcode core */ });
//   net.send(packetBytes);  // framed automatically

export const FRAME_HEADER = 4;
export const MAX_FRAME_PAYLOAD = 528;
export const MAX_FRAME_BYTES = FRAME_HEADER + MAX_FRAME_PAYLOAD;
export const DECODER_BUFFER = 2 * MAX_FRAME_BYTES;

export const ERR_FRAME_CAP = -31;
export const ERR_FRAME_LENGTH = -32;
export const ERR_FRAME_CHECKSUM = -33;
export const ERR_FRAME_OVERFLOW = -34;
export const ERR_FRAME_EMPTY = -35;

export function errorName(code) {
  switch (code) {
    case ERR_FRAME_CAP: return "frame: output buffer too small";
    case ERR_FRAME_LENGTH: return "frame: length out of range";
    case ERR_FRAME_CHECKSUM: return "frame: checksum mismatch";
    case ERR_FRAME_OVERFLOW: return "frame: decoder buffer overflow";
    case ERR_FRAME_EMPTY: return "frame: empty payload";
    default: return "frame: unknown error";
  }
}

// FNV-1a-32 folded to 16 bits; identical to netcode_frame.checksum.
export function checksum(bytes) {
  let h = 0x811c9dc5;
  for (let i = 0; i < bytes.length; i++) {
    h ^= bytes[i];
    h = Math.imul(h, 0x01000193) >>> 0;
  }
  return (h ^ (h >>> 16)) & 0xffff;
}

// Encode one frame. Returns a Uint8Array of length 4 + payload.length.
export function encodeFrame(payload) {
  if (!payload || payload.length === 0) throw new RangeError(errorName(ERR_FRAME_EMPTY));
  if (payload.length > MAX_FRAME_PAYLOAD) throw new RangeError(errorName(ERR_FRAME_LENGTH));
  const out = new Uint8Array(FRAME_HEADER + payload.length);
  out[0] = payload.length & 0xff;
  out[1] = (payload.length >>> 8) & 0xff;
  const cs = checksum(payload);
  out[2] = cs & 0xff;
  out[3] = (cs >>> 8) & 0xff;
  out.set(payload, FRAME_HEADER);
  return out;
}

// Stream decoder over a byte stream. `next()` returns a Uint8Array payload,
// or null when more bytes are needed. Malformed frames consume their header
// (or full bad frame) and throw an Error carrying `.code` and `.frameError`.
export class FrameDecoder {
  constructor() {
    this.buf = new Uint8Array(DECODER_BUFFER);
    this.len = 0;
    this.frames = 0;
    this.lengthErrors = 0;
    this.checksumErrors = 0;
    this.overflowErrors = 0;
  }

  reset() {
    this.len = 0;
  }

  pending() {
    return this.len;
  }

  _consume(n) {
    this.buf.copyWithin(0, n, this.len);
    this.len -= n;
  }

  _fail(code) {
    const err = new Error(errorName(code));
    err.code = code;
    err.frameError = true;
    throw err;
  }

  feed(chunk) {
    if (chunk.length > DECODER_BUFFER - this.len) {
      this.overflowErrors++;
      this.len = 0;
      this._fail(ERR_FRAME_OVERFLOW);
    }
    this.buf.set(chunk, this.len);
    this.len += chunk.length;
  }

  next() {
    if (this.len < FRAME_HEADER) return null;
    const plen = this.buf[0] | (this.buf[1] << 8);
    if (plen === 0 || plen > MAX_FRAME_PAYLOAD) {
      this.lengthErrors++;
      this._consume(FRAME_HEADER);
      this._fail(ERR_FRAME_LENGTH);
    }
    if (this.len < FRAME_HEADER + plen) return null;
    const want = this.buf[2] | (this.buf[3] << 8);
    const payload = this.buf.slice(FRAME_HEADER, FRAME_HEADER + plen);
    const got = checksum(payload);
    if (want !== got) {
      this.checksumErrors++;
      this._consume(FRAME_HEADER + plen);
      this._fail(ERR_FRAME_CHECKSUM);
    }
    this._consume(FRAME_HEADER + plen);
    this.frames++;
    return payload;
  }
}

export class NetcodeWs {
  constructor() {
    this.dec = new FrameDecoder();
    this.ws = null;
    this.sent = 0;
    this.received = 0;
    this.bytesSent = 0;
    this.bytesReceived = 0;
    this.errors = 0;
    this._frameCb = null;
    this._errorCb = null;
    this._closeCb = null;
    this._openResolve = null;
    this._openReject = null;
  }

  connect(url) {
    return new Promise((resolve, reject) => {
      this._openResolve = resolve;
      this._openReject = reject;
      const ws = new WebSocket(url);
      ws.binaryType = "arraybuffer";
      this.ws = ws;
      ws.onopen = () => {
        if (this._openResolve) this._openResolve();
      };
      ws.onerror = (e) => {
        if (this._openReject) this._openReject(new Error("websocket error"));
      };
      ws.onclose = () => {
        if (this._closeCb) this._closeCb();
      };
      ws.onmessage = (ev) => {
        const bytes = new Uint8Array(ev.data);
        this.bytesReceived += bytes.length;
        try {
          this.dec.feed(bytes);
        } catch (err) {
          this.errors++;
          if (this._errorCb) this._errorCb(err);
          return;
        }
        for (;;) {
          let payload;
          try {
            payload = this.dec.next();
          } catch (err) {
            this.errors++;
            if (this._errorCb) this._errorCb(err);
            continue;
          }
          if (payload === null) break;
          this.received++;
          if (this._frameCb) this._frameCb(payload);
        }
      };
    });
  }

  onFrame(cb) { this._frameCb = cb; }
  onError(cb) { this._errorCb = cb; }
  onClose(cb) { this._closeCb = cb; }

  send(payload) {
    if (!this.ws || this.ws.readyState !== 1) throw new Error("websocket not open");
    const frame = encodeFrame(payload);
    this.ws.send(frame);
    this.sent++;
    this.bytesSent += frame.length;
  }

  close() {
    if (this.ws) this.ws.close();
  }
}
