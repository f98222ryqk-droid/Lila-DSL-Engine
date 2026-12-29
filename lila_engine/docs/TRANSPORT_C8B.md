# C8b — real netcode transport, loopback discovery, engine timetravel wiring

Status: C8b (Agent-C). Builds on C8 (`docs/MULTIPLAYER_C8.md`). The netcode
core `runtime/src/netcode.zig` is unchanged. The shipped Wasm module is
unchanged (delta 0 bytes): none of these files are imported by the engine
runtime or the Wasm build.

## Files

| File | Role |
|---|---|
| `runtime/src/netcode_frame.zig` | Socket-free stream framing for `LC8N` packets: `len u16 LE | checksum u16 LE | payload`, streaming decoder with resync after a bad frame. Builds for `wasm32-freestanding` (193-byte object). |
| `runtime/src/netcode_transport_tcp.zig` | Native-only (libc sockets) TCP listener/connection on `127.0.0.1` plus a loopback UDP discovery responder/client. Not imported by the core. |
| `runtime/src/probe_netcode_tcp.zig` | Self-test (framing error legs), authority (`server`) and client (`client`) modes for the real two-process TCP scenario. |
| `web/netcode_ws.js` | Browser WebSocket helper: same framing as `netcode_frame.zig`, `FrameDecoder`, `NetcodeWs` wrapper over the browser `WebSocket` API. No DOM/Node import dependency. |
| `scripts/netcode_ws_test.mjs` | Node 24 + headless Chromium WebSocket test against a minimal RFC 6455 server. |
| `runtime/src/probe_net_engine.zig` | Engine `timetravel` rollback wiring: REAL `engine.frame()` VM, 2 MB `timetravel.Snapshot` restore, remote inputs carried as framed `LC8N` INPUT packets over a loopback TCP pair. |
| `scripts/test_C8b_transport.sh` | Gate: framing self-test, two-process TCP scenario twice, WebSocket Node+Chromium, engine probe, `--sabotage`. |

## Wire frame

```
0  payload_len u16 LE      2  checksum u16 LE      4  payload bytes
payload = one LC8N packet (netcode.zig), 16..528 bytes
checksum = low 16 bits of FNV-1a-32 over payload
```

Decode limits: `payload_len` 1..528; 0 or larger is `ERR_FRAME_LENGTH`
(header consumed); a checksum mismatch is `ERR_FRAME_CHECKSUM` (full bad frame
consumed, so the next frame decodes cleanly). Decoder buffer is 2 max frames
(1064 bytes); overflow resets the buffer and returns `ERR_FRAME_OVERFLOW`.
Frame codes are `-30..-35`; core codes stay `-1..-21`.

## Loopback discovery

The authority opens a UDP socket on `127.0.0.1:<discovery port>` and answers a
4-byte probe `LC8Q` with 8 bytes: `LC8B` + TCP port (u16 LE) + 2 reserved
bytes. The clients are started with only the discovery port and learn the
ephemeral TCP port from the reply. This is loopback discovery only: no LAN
broadcast, multicast, mDNS, NAT traversal or relay.

## Two-process TCP scenario

Same fixture simulation and scripted inputs as C8 (`netcode_fixture.zig`,
`buttonsFor`), two client OS processes, one authority OS process:

- clients discover the authority over UDP, connect over TCP, send `PKT_JOIN`;
- the authority learns each connection's endpoint from its first valid JOIN,
  so accept order does not matter;
- client B's JOIN is held by the probe until authority tick 24, giving the
  same mid-match join as C8;
- the authority steps tick T only when every joined player's input for T has
  arrived (lockstep), so the state hashes are deterministic across runs while
  traffic counts stay timing-dependent;
- checkpoints at ticks 60 and 120 wait until both clients acknowledge.

Pinned hashes (both runs, authority and both clients):

| Checkpoint | Hash |
|---|---|
| tick 60 | `0xe11aff40878f7de0` |
| tick 120 | `0xd7ec0284743863d` |

Measured in the gate (run 1, loopback TCP): 2 joins, 216 accepted inputs,
0 duplicate/conflict/late inputs, 0 packet/delta/frame errors, 2 discovery
replies; client A (joined tick 0) rollbacks 72, max depth 15; client B (joined
tick 24) rollbacks 70, max depth 15. Rollback counts vary slightly by timing
(observed 70..73 A, 70..71 B); the gate checks `rollbacks >= 1` and
`1 <= maxdepth <= 16` instead of pinning them. Wire bytes and snapshot/delta
counts vary with ACK timing and are logged as `MEASURE` lines only.

## WebSocket

`web/netcode_ws.js` uses one binary WebSocket message per frame and the same
frame bytes as the Zig module (cross-checked against two fixed vectors:
JOIN checksum `0x7849`, INPUT checksum `0xc048`). The Node test runs a minimal
RFC 6455 server (handshake, masked client frames, binary replies) and checks:

- framing vectors, split-frame reassembly, bad checksum code -33 and recovery,
  empty payload rejection;
- Node 24 global WebSocket via `NetcodeWs`: INPUT/SNAPSHOT exchange is
  byte-identical; a bad-checksum frame is reported once and the next good
  frame is delivered;
- headless Chromium page (Playwright): the same exchange inside a real
  browser module context.

## Engine timetravel wiring

`probe_net_engine` loads a small generated cart (`net_cart.lila`, 12 keys:
bits 0..3 local player, bits 8..11 remote player), runs the real
`engine.frame()` loop and `timetravel.stateHash(frame)`:

1. Golden pass: both inputs known, 120 frames; hashes stored.
2. Restore the frame-0 `timetravel.Snapshot` and replay: final hash must equal
   the golden final hash (`timetravel_exact=YES`).
3. Predictive pass: remote input for tick T is sent as a framed `LC8N`
   `PKT_INPUT` command over a real loopback TCP pair and delivered D=4 frames
   late; the local side predicts hold-last and rolls back with
   `timetravel.Snapshot.restore()` and a D+1 snapshot ring, re-simulating
   through the same `engine.frame()` path. Every re-simulated hash must equal
   the golden hash for that frame.

Measured: 120 frames, latency 4, rollbacks 3, re-simulated frames 12, max
depth 4, mismatches 0, `timetravel_exact=YES`, `converged=YES`, 120 framed
packets sent and received, 0 TCP/frame errors; golden final hash
`0xd17fa4ed7b0882f9`.

Note: `netcode.zig` snapshot/delta state is capped at 400 bytes, so the
engine probe uses the core's `LC8N` INPUT packet format and C8b framing, not
its snapshot transport; engine state stays in the engine's 2 MB timetravel
snapshots. The probe is an adapter, not a change to `engine.zig` or
`runner.zig`.

## Gate results

Clean run: `C8B RESULT: 29 passed, 0 failed`. Framing self-test 17/17.
`sabotage` run: exit 1, both faults landed and were caught:

- (a) `netcode_frame.zig` ignores checksum mismatches: framing self-test
  `FRAME ok=16 total=17`, `decode_bad_checksum` mismatch;
- (b) `netcode_transport_tcp.zig` flips one payload byte on send: the
  authority produces no valid result under corrupted frames.

## Security limits

- Plain TCP/UDP on loopback with no TLS, authentication or encryption. Any
  local process can connect, join, spoof an endpoint before its JOIN, or send
  malformed frames. The checksum is an error-detection hash, not a MAC.
- No rate limiting, connection limit, backpressure beyond a small decode
  buffer, or denial-of-service handling. A peer that sends an oversized or
  malformed frame gets a counted error, not a ban.
- Discovery is unauthenticated loopback UDP: any local process can answer a
  probe with a different port. No verification of the responder.
- TCP scenario runs in lockstep on one machine; no clock sync, rollback
  beyond the core's 16-tick cap, or packet-loss/reordering model (TCP already
  orders and retransmits).
- Frame checksum is 16-bit FNV-1a folded: suitable for catching transport
  bugs, not adversarial corruption.

## Not verified

- macOS/Windows hosts, non-loopback or real internet networks, NAT, LAN
  broadcast/multicast discovery, IPv6, TLS/DTLS, WebRTC, relays.
- Browser Wasm core (`wasm.zig`) loading `netcode_frame.zig` at runtime: the
  module builds for `wasm32-freestanding` and the JS mirror is tested in
  Chromium, but no engine page calls the netcode yet.
- A browser path that moves real engine snapshots over WebSocket: the
  snapshot format limit (400 bytes) stands; the engine probe is native and
  in-process for the TCP pair.
- Only Chromium is tested (headless shell via Playwright); Firefox/Safari
  WebSocket behavior is not exercised.
- Engine probe uses only the 414-byte fixture cart; real game carts and
  player input devices are not tested.
