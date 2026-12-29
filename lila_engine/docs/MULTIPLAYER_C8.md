# Multiplayer SDK — Slice C8

Status: C8 (Agent-C). The core is `runtime/src/netcode.zig`. It has **no socket
dependency** and compiles for native tests and for `wasm32-freestanding`. The
test transport (`runtime/src/netcode_transport.zig`) is an in-process simulator
with latency and deterministic packet loss. No engine runtime file was changed
by this slice; the shipped Wasm module is unchanged (delta 0 bytes).

## What is in this slice

| File | Role |
|---|---|
| `runtime/src/netcode.zig` | Socket-free core: input command stream, `LC8S` snapshot format, `LC8D` delta format, `LC8N` packet format, authority, client prediction/rollback, named error codes. |
| `runtime/src/netcode_fixture.zig` | Deterministic two-player f32 fixture simulation used by the probe/gate. 84-byte state. Not imported by the engine runtime or shipped Wasm. |
| `runtime/src/netcode_transport.zig` | In-process reference transport: FIFO delivery, tick latency, deterministic loss, optional duplicate INPUT packets, counters. Probe/gate only; not imported by the core. |
| `runtime/src/probe_netcode.zig` | 23 error checks + two 120-tick scenarios (0% and 10% loss, client B joins at tick 24, barriers at ticks 60/120). |
| `scripts/test_C8_multiplayer.sh` | Gate: clean run, Wasm core build, determinism, pinned hashes/measurements, `--sabotage`. |

## New public types and functions

### Core (`netcode.zig`)

- `InputCmd`: `{ tick: u32, player: u8, buttons: u8, seq: u16 }`; 8-byte
  encoding/decoding via `encodeCmd` / `decodeCmd`. `player` is 0..3.
- `SnapshotView`: `{ tick: u32, state: []const u8 }`; `encodeSnapshot`,
  `parseSnapshot`.
- `DeltaTicks`: `{ base_tick: u32, tick: u32 }`; `deltaTicks` validates a delta
  header without applying it.
- `makeDelta`, `applyDelta`: build/apply byte-run deltas with base tick, base
  FNV-1a-32 state hash and state length.
- `PacketView`: `{ kind, sender, recipient, tick, payload }`; `encodePacket`,
  `parsePacket`.
- `Sim`: callback table `{ ctx, beginFn, inputFn, endFn, hashFn, captureFn,
  restoreFn }`. The contract is: `hashFn` equals `hashBytes` of `captureFn`
  bytes; `restoreFn` restores the state from captured bytes.
- `Transport`: `{ ctx, sendFn }`; `send(sender, recipient, bytes)`. Endpoints:
  `0` authority, `1..=MAX_PLAYERS` client for player endpoint-1.
- `Authority`: joined clients, per-tick input ring, 64-slot snapshot history,
  ACK tracking, counters; `initAuthority`, `authorityOnPacket`,
  `authorityStep`, `authorityResendState`, `authorityHashAt`,
  `authorityCurrentHash`.
- `Client`: local sim, frontier, pending inputs, predicted hashes, 64-slot
  authoritative state ring, counters; `initClient`, `clientSetJoinLead`,
  `clientRequestJoin`, `clientOnPacket`, `clientPredict`, `clientHashAt`.
- `stepTick(sim, tick, cmds)`: the one deterministic tick path. Authority
  stepping, client prediction and rollback replay all call it. Rollback does
  not add a second replay implementation.

### Reference transport (`netcode_transport.zig`)

- `SimNet` options: `latency` in ticks (probe uses 2), `loss_percent` (0 or 10
  in the gate), `duplicate_inputs` (true in the gate), `seed`.
- `SimNet.transport()`, `advance()`, `popDue()`, and counters for sent,
  delivered, duplicated, dropped, overflow, input/state/ACK packets.
- `MAX_INFLIGHT = 512` queued packets; overflow increments a counter and drops.

## Limits and options (hard constants)

| Constant | Value | Meaning |
|---|---:|---|
| `MAX_PLAYERS` | 4 | Player ids 0..3; endpoints 1..4; authority endpoint 0. |
| `MAX_STATE_BYTES` | 400 | Maximum serialized state bytes. |
| `SNAPSHOT_HEADER` | 16 | `LC8S` header bytes. |
| `MAX_SNAPSHOT_BYTES` | 512 | Maximum encoded snapshot size. |
| `DELTA_HEADER` | 28 | `LC8D` header bytes. |
| `MAX_DELTA_BYTES` | 256 | Maximum encoded delta size; a larger delta falls back to a snapshot on the authority. |
| `MAX_DELTA_ENTRIES` | 32 | Maximum changed byte runs in a delta. |
| `MAX_CMD_BYTES` | 8 | Encoded input command size. |
| `PKT_HEADER` | 16 | `LC8N` header bytes. |
| `MAX_PACKET_BYTES` | 528 | `PKT_HEADER + MAX_SNAPSHOT_BYTES`. |
| `HISTORY_TICKS` | 64 | Snapshot/input/state rings on authority and clients. |
| `MAX_ROLLBACK_DEPTH` | 16 | Client stops advancing prediction when `frontier - confirmed_tick` reaches this. |
| `MAX_JOIN_LEAD` | 8 | Maximum join fast-forward ticks; `clientSetJoinLead` rejects larger values. Probe uses `2 * latency = 4`. |
| `FORMAT_VERSION` | 1 | Snapshot, delta and packet version field. |
| `SNAPSHOT_MAGIC` | `LC8S` | Snapshot magic. |
| `DELTA_MAGIC` | `LC8D` | Delta magic. |
| `PACKET_MAGIC` | `LC8N` | Packet magic. |

Client option: `join_lead` (set by `clientSetJoinLead`). When the first join
snapshot arrives at tick T, the client restores T, then fast-forwards `join_lead`
ticks with zero commands and sets its frontier to `T + join_lead`. With
`latency = 2`, `join_lead = 4` makes the client's first command tick match the
authority step that receives it. Ticks in the lead were already stepped by the
authority without this client's inputs. The fixture state uses f32 player math
(plus u32 tick/score counters); no new f64 state is introduced.

## Wire formats

### Input command (8 bytes, payload of `PKT_INPUT`)

`tick u32 | player u8 | buttons u8 | seq u16`, little-endian.

Dedupe law on the authority, keyed by `(player, tick)` in the 64-tick input
ring:
- first valid command for a player+tick is recorded once;
- same player+tick with identical `buttons` and `seq` is ignored and counted in
  `duplicates_ignored`;
- same player+tick with different payload is rejected with
  `ERR_INPUT_CONFLICT` and counted in `conflicts_rejected`;
- commands with `tick < authority.tick` are ignored and counted in
  `late_ignored`; commands at or beyond `tick + 64` return `ERR_BAD_ARG`.

### Snapshot `LC8S` (version 1, header 16 bytes)

```
0  magic u32 "LC8S"      4  version u16 = 1      6  reserved u16 = 0
8  tick u32             12  state_len u32        16 state bytes
```

`parseSnapshot` rejects short input, wrong magic, wrong version, state_len over
400, total over 512, and any length mismatch with the actual buffer.

### Delta `LC8D` (version 1, header 28 bytes)

```
0  magic u32 "LC8D"      4  version u16 = 1      6  reserved u16 = 0
8  base_tick u32        12  tick u32
16 base_hash u32        20  state_len u32
24 entry_count u16      26  reserved u16 = 0
28 entries: { offset u16, len u16, new_bytes[len] }  (sorted, non-overlapping)
```

`makeDelta` stores only changed byte runs. `applyDelta` checks magic, version,
tick order, state length, base state FNV-1a-32 hash, entry count/bounds, sorted
non-overlapping ranges and exact total length; it rejects trailing/truncated
bytes. An authority delta is built from the client's acknowledged tick snapshot;
if no base exists or the delta would exceed the limits, the authority sends a
full snapshot instead.

### Packet `LC8N` (version 1, header 16 bytes)

```
0  magic u32 "LC8N"      4  version u16 = 1      6  type u8
7  sender u8              8  recipient u8         9  reserved u8 = 0
10 payload_len u16       12  tick u32            16 payload bytes
```

Types: `PKT_JOIN=1`, `PKT_INPUT=2`, `PKT_ACK=3`, `PKT_SNAPSHOT=4`,
`PKT_DELTA=5`. Join/ACK have empty payloads. State packets carry the snapshot
or delta bytes; their header `tick` must equal the format tick.

Authority step order: gather the recorded commands for the current tick, call
`stepTick` once, increment tick, capture/encode the new snapshot into the
history ring, then send each joined client a delta from its ACKed base or a
snapshot. `authorityResendState` re-sends to clients whose ACK is behind the
current tick. Clients re-ACK duplicate/stale state so one lost ACK cannot stall
the stream.

Client rollback: when authoritative state at tick T arrives and predicted state
at T differs, the client restores T via `Sim.restoreFn`, trims pending commands
before T, and replays pending local commands for ticks T..frontier-1 through
`stepTick`. `max_depth` records the largest `frontier - T` rolled back;
prediction stops advancing at `MAX_ROLLBACK_DEPTH` (16). If the predicted hash
at T matches, no rollback is counted.

## Error codes

All are returned as `i32`; `errorName(code)` gives a text description.

| Code | Value | Meaning |
|---|---:|---|
| `ERR_OK` | 0 | Success. |
| `ERR_BAD_ARG` | -1 | Bad argument, tick range, or unsupported join lead. |
| `ERR_STATE_CAP` | -2 | State exceeds 400 bytes or cannot be restored. |
| `ERR_SNAPSHOT_CAP` | -3 | Snapshot exceeds 512 bytes or output buffer is too small. |
| `ERR_SNAPSHOT_MAGIC` | -4 | Snapshot magic is not `LC8S`. |
| `ERR_SNAPSHOT_VERSION` | -5 | Snapshot version is not 1. |
| `ERR_SNAPSHOT_SIZE` | -6 | Snapshot length/header mismatch or over limits. |
| `ERR_DELTA_CAP` | -7 | Delta exceeds 256 bytes, 32 entries, or output buffer. |
| `ERR_DELTA_MAGIC` | -8 | Delta magic is not `LC8D`. |
| `ERR_DELTA_VERSION` | -9 | Delta version is not 1. |
| `ERR_DELTA_SIZE` | -10 | Delta is truncated, has trailing bytes, or bad state length. |
| `ERR_DELTA_BASE` | -11 | Delta base hash or base length does not match. |
| `ERR_DELTA_RANGE` | -12 | Delta entry range is empty, out of bounds, unsorted, or tick order is bad. |
| `ERR_PACKET_CAP` | -13 | Packet exceeds 528 bytes or output buffer. |
| `ERR_PACKET_MAGIC` | -14 | Packet magic is not `LC8N`. |
| `ERR_PACKET_VERSION` | -15 | Packet version is not 1. |
| `ERR_PACKET_TYPE` | -16 | Unknown or wrong packet type. |
| `ERR_PACKET_SIZE` | -17 | Packet length/payload is malformed. |
| `ERR_BAD_PLAYER` | -18 | Player/endpoint out of range or sender/recipient mismatch. |
| `ERR_NOT_JOINED` | -19 | Client has not received a join snapshot, or input before join. |
| `ERR_INPUT_CONFLICT` | -20 | Conflicting duplicate input for the same player+tick. |
| `ERR_TRANSPORT` | -21 | Transport callback is missing or returned a failure. |

The probe's 23 error checks cover all 22 named codes (including `ERR_OK`
through first/duplicate input checks). The gate pins `ERRORS ok=23 total=23`.

## Gate and measured numbers

Clean run (`bash lila_engine/scripts/test_C8_multiplayer.sh`): **100 passed,
0 failed**. Sabotage run (`--sabotage`): exit 1; both faults landed and were
caught.

Reference setup: 2 clients (A from tick 0; B joins at tick 24), one authority,
transport latency 2 ticks, FIFO delivery, INPUT packets duplicated, seed
`0xC8C85EED12345678`. Checkpoints at authority ticks 60 and 120 with barriers
that resend state until clients confirm and the authority receives their ACKs.
Hashes are FNV-1a-64 over the reconstructed state bytes.

| Measurement | 0% loss | 10% loss |
|---|---:|---:|
| Authority hash at frame 60 | `0xb104d6e1101a9faa` | `0xb104d6e1101a9faa` |
| Authority hash at frame 120 | `0x50115096b533034b` | `0x36d49672e946b2de` |
| Client A / B hash at frame 60 | same as authority | same as authority |
| Client A / B hash at frame 120 | same as authority | same as authority |
| Mid-match join B snapshot tick | 24 | 24 |
| Max rollback depth A / B | 3 / 3 | 3 / 3 |
| Rollback count A / B | 72 / 75 | 61 / 69 |
| Rollback frames A / B | 215 / 223 | 182 / 205 |
| Prediction cap pauses A / B | 0 / 0 | 0 / 0 |
| Authority inputs recorded | 212 | 209 |
| Duplicate inputs ignored | 212 | 174 |
| Snapshots sent / deltas sent | 16 / 224 | 14 / 224 |
| Packets sent / dropped / delivered | 910 / 0 / 904 | 876 / 96 / 774 |
| Wire bytes attempted | 38,408 (320.1 B/tick) | 37,730 (314.4 B/tick) |
| Wire bytes delivered | 38,140 (317.8 B/tick) | 33,072 (275.6 B/tick) |
| Packets overflow | 0 | 0 |
| Packet/delta errors | 0 | 0 |

Notes on these numbers:
- The loss-10 authority hash at frame 120 is legitimately different from the
  loss-0 hash: 3 accepted client inputs had both duplicate copies dropped, so
  the authority's state differs. In both runs the clients match the authority
  exactly at both checkpoints.
- Wire bytes include all headers, duplicate INPUT copies and ACKs in the
  simulated network, and count attempted bytes before loss. These are simulation
  measurements, not real-network throughput predictions.
- Clean probe wall time measured by the gate was **3 ms** (`ReleaseFast` on the
  shared VM; 23 error checks + both 120-tick scenarios; build time excluded).
  Per-tick CPU cost was not isolated as a separate benchmark.
- Core Wasm object: `netcode_wasm.o` built with `-target wasm32-freestanding
  -OReleaseSmall` is **193 bytes**; it is not linked into the shipped engine
  Wasm, so the shipped Wasm delta is 0.
- State size in the fixture is 84 bytes; an encoded snapshot is 100 bytes.

## Honest benefit

- One deterministic core with explicit ownership: transport callback in, tick
  and state bytes out. The same code builds natively and for Web/Wasm without
  pulling in sockets or an OS.
- Versioned snapshot/delta/packet formats make compatibility and size limits
  explicit; wrong magic, version, base hash, range or length fails with a
  named error instead of silently producing bad state.
- Duplicate and conflicting inputs are handled by the authority; a duplicate
  packet cannot apply twice.
- Rollback uses the same deterministic tick path as prediction and the
  authority, and the depth cap bounds how far prediction can run ahead.
- Late join starts from an authoritative snapshot and reaches the same state as
  the existing client at both checkpoints in the gate.

## Security limits

- No authentication, authorization, encryption or integrity protection on the
  wire. A transport that lets an attacker set endpoint ids can spoof JOIN,
  INPUT or ACK packets; the core only checks that sender/recipient/player/tick
  are internally consistent.
- No anti-cheat: the authority trusts any valid `buttons` byte for a joined
  player's tick and applies it. Clients predict locally and can send arbitrary
  inputs within the history window; game-specific legality checks are the
  game's job.
- No rate limiting, connection limits, memory quotas, amplification control or
  denial-of-service handling. Transport queue overflow is counted and packets
  are dropped; malformed packets return errors.
- Replay protection is only the per-player-tick dedupe ring (64 ticks) plus
  late-tick rejection; there is no session nonce or cryptographic replay
  protection. `seq` travels but dedupe is by `(player, tick)`.
- Reference transport loss is a deterministic hash of seed/sequence/endpoints,
  not a network model; it has no reordering, jitter, MTU or congestion
  behavior. It is test infrastructure only.

## Not covered

- Real internet transport, UDP/TCP sockets, NAT traversal, STUN/TURN, relays,
  WebRTC, and WebSocket in the browser. The Zig runtime has no socket layer and
  no WebSocket imports in Wasm; a browser host must bridge network bytes into
  this core through `Transport`.
- Local discovery / zero-config LAN discovery. The core takes endpoints from its
  transport; `hosting/net` has no discovery layer and `scripts/net_rig.sh` uses
  manual UDP bootstrap endpoints.
- Encryption/TLS/DTLS, authentication, matchmaking, lobbies, accounts, server
  browser, anti-cheat and server-side input legality.
- Wiring the core to the engine's `timetravel.zig` snapshots, `hostopt.zig`
  LDL1 delta ring or `runner.zig` LIR2 movie replay. C8's rollback uses the
  generic `Sim` capture/restore callbacks and the core's single `stepTick`
  deterministic path; the fixture is not the engine VM.
- A real two-process socket gate. The C8 reference transport is in-process (as
  allowed by the slice requirements); the gate runs two independent probe
  processes and compares their output byte-for-byte for determinism, but no
  packets cross OS processes. Existing `hosting/net/lilanet_udp.c` and
  `scripts/net_rig.sh` remain the separate UDP loopback reference and are not
  part of this gate.
- More than 4 players, state larger than 400 bytes, deltas larger than 256
  bytes (falls back to snapshot), or history longer than 64 ticks.
- Compression other than byte runs, partial state updates outside deltas, and
  prediction of other clients' inputs (clients replay only their own pending
  commands; missing remote inputs are zero until authoritative state arrives).
