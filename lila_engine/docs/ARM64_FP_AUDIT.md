# ARM64 FPCR audit against x86-64 MXCSR 0x1F80 (V3)

Date: 2026-12-29. Scope: `runtime/src/fpenv.zig`, `runtime/src/fp_arm64_audit.zig`,
`scripts/test_v3.sh`, `scripts/preflight_qemu.sh`, `.github/workflows/arm64-fp.yml`.

## Reference: x86-64 MXCSR locked value 0x1F80

`0x1F80` = 0b0001_1111_1000_0000.

| MXCSR bits | Field | Locked value | Meaning |
|---|---|---|---|
| 0..5 | exception flags IE..PE | cleared | status only |
| 6 | DAZ | 0 | denormals kept |
| 7..12 | masks IM..PM | 1 (bits 7..12) | exceptions masked, no traps |
| 13..14 | RC | 00 | round to nearest even (RNE) |
| 15 | FTZ | 0 | subnormals kept |

`X86_MXCSR_LOCKED = 0x1F80` is now a named constant in `fpenv.zig`.
Before lock the test writes 0xFFC0 (masks + FTZ + DAZ + RC=11), then checks that
`lock()` produces exactly `0x1F80` and `isLocked() == true`.

## ARM64 FPCR layout (different field positions, same u32 container)

The comment "bits are packed into the same u32 shape as MXCSR" was wrong: both
fit in 32 bits, but the layouts differ and the values are not interchangeable.

| FPCR bits | Field | Locked value | x86 policy equivalent |
|---|---|---|---|
| 0..4, 7 | IOC..IXC, IDC | status only | exception flags |
| 8..12, 15 | IOE DZE OFE UFE IXE IDE trap enables | 0 (traps off) | MXCSR masks bits 7..12 = 1 |
| 19 | FZ16 | 0 | no half-precision flush |
| 22..23 | RMode | 00 (RNE) | RC bits 13..14 = 00 |
| 24 | FZ | 0 | FTZ bit 15 = 0 |
| 25 | DN (default NaN) | 1 | canonical NaN output `0x7FC00000` |
| 26 | AHP | 0 | no alternative half precision |

Constants in `fpenv.zig`:

- `ARM_FZ16_BIT = 1 << 19`
- `ARM_RMODE_MASK = 0x00C0_0000`
- `ARM_FZ_BIT = 1 << 24`
- `ARM_DN_BIT = 1 << 25`
- `ARM_AHP_BIT = 1 << 26`
- `ARM_TRAP_MASK = 0x0000_9F00`
- `ARM_CLEAR_MASK = FZ16 | RMode | FZ | AHP | TRAP_MASK`
- `ARM_DN_BIT` is SET by `armLockedValue(old) = (old & ~ARM_CLEAR_MASK) | ARM_DN_BIT`.

## Findings and fixes

1. **Trap enables and AHP were left untouched.** `lock()` cleared only
   FZ/FZ16/RMode. A host that left a trap enable set would trap on a later
   inexact/underflow result; AHP changes half-precision rounding. Both are now
   cleared (`ARM_CLEAR_MASK`), and `isLocked()` requires them clear.
2. **Default NaN (DN) was not set on ARM64.** Payload propagation made the raw
   result of a NaN operation depend on the ARM instruction. `lock()` now sets
   DN=1 so ARM64 hardware produces the default NaN `0x7FC00000` / `0x7FF8...`;
   `isLocked()` requires DN set. Boundary `canonF32`/`canonF64` still fold every
   NaN, because QEMU does not emulate DN (see below).
3. **`testOnlySetFtz` wrote x86 bits into FPCR.** It used `MASK_BOTH`
   (FTZ bit 15, DAZ bit 6). On ARM64 bit 15 is the IDE trap enable and bit 6 is
   reserved. It now uses `ARM_FZ_BIT` on ARM64 and `MASK_BOTH` on x86.
4. **Header comment claimed identical bit packing.** Corrected to document the
   real mapping in the table above.
5. **`isLocked()` did not check DN or the new bits.** Now calls
   `armValueLocked(v)`: clear `ARM_CLEAR_MASK` and DN set.

## Execution proof

`runtime/src/fp_arm64_audit.zig` is built twice by `scripts/test_v3.sh`:

- x86-64 native (`-O ReleaseSafe -lc`), checks MXCSR 0x1F80, canonicalization,
  subnormals, RNE ties, and prints the parity digest.
- aarch64-linux-musl static (`-target aarch64-linux-musl -O ReleaseSafe -lc`),
  run by `qemu-aarch64-static` 7.2.0 on x86-64 (or natively on an ARM64 host).

Checks on the ARM64 binary (30 checks, 0 failures):

- FPCR write/readback for FZ, FZ16, RMode 01/10/11, DN, AHP.
- Dirty FPCR `0x05480000` (FZ+FZ16+RMode+AHP) -> `lock()` -> `0x02000000`
  (DN set, all stale bits clear), `isLocked() == true`.
- `restore()` writes the exact pre-lock value `0x05480000`; `guard()` restores
  its host value after scope exit.
- Subnormal preservation: f32 min subnormal doubled = `0x00000002`; f64 min
  subnormal doubled = `0x0000000000000002` (FZ/FZ16 clear).
- RNE ties: `1.0 + 2^-24 = 0x3F800000`; `0x3F800001 + 2^-24 = 0x3F800002`.
- Canonical NaN: every NaN case folds to `0x7FC00000` via `canonF32`; f64 folds
  to `0x7FF8000000000000` via `canonF64`.
- Parity digest over f32 and f64 patterns and + - * / sqrt after canonicalization:
  x86-64 and ARM64 both print `digest32=0x5d0f00982c0b49dc`
  `digest64=0x852b12b43e5de1be`.

Sabotage legs (`FP_ARM64_SABOTAGE=...`, all exit 1 with the marker in output):

| Leg | Fault landed | Killed by |
|---|---|---|
| `fz` | set FPCR.FZ after lock | subnormal check (fails 3 checks) |
| `dn` | clear FPCR.DN after lock | DN/locked check (fails 3 checks) |
| `round` | set RMode=01 after lock | RNE tie check (fails 3 checks) |
| `restore` | clear FZ after `restore()` | restore value mismatch (fails 2 checks) |

## What QEMU does not verify (named, not hidden)

NOT VERIFIED in this workspace: ARM64 hardware execution of FPCR DN and trap
enables, and the GitHub Actions ARM64 run. The QEMU run and its limits below
are the executed evidence.

- QEMU 7.2.0 user-mode does not store the FPCR trap-enable bits: writing
  `0x00009F00` reads back `0x00000000`. The test reports `traps writable=0x00000000`
  and only checks that lock clears any writable trap bits. Real ARM64 hardware
  trap-enable behaviour is NOT verified here.
- QEMU 7.2.0 ignores FPCR.DN for arithmetic: `0/0` raw result is `0xFFC00000`
  and `qNaN + 1` propagates the payload `0x7FC12345` instead of returning the
  default NaN. The lock still sets and reads back DN, and the engine contract is
  enforced by `canonF32`/`canonF64`, which is what the parity digest proves.
- ARM64 hardware execution is NOT verified in this workspace. The added CI
  workflow `.github/workflows/arm64-fp.yml` runs the same gate on GitHub's
  `ubuntu-24.04-arm` runner (real ARM64) and on `ubuntu-latest` with QEMU; the
  workflow has not been run in this workspace.
