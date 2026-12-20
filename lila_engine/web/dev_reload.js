// web/dev_reload.js — Slice 5 dev fast-reload helper.
// Polls a dev-status JSON written by `lilac build --dev --status ...`; when
// the artifact revision changes it fetches the new cartridge and applies it
// through the host's existing hot-swap bridge. WGSL validation results are
// mirrored here: a broken shader records its named error and the last good
// shader hash/result stays live, so the viewport never goes black.
//
// The same object is usable from a browser (fetch defaults) and from the Node
// harness (readStatus/readArtifact callbacks supplied by the caller).

export function createDevReloader(opts = {}) {
  const host = opts.host || null;
  const fetchImpl = opts.fetchImpl || (typeof fetch === "function" ? fetch : null);

  const readStatus = opts.readStatus || (async () => {
    if (!fetchImpl || !opts.statusUrl) return null;
    const r = await fetchImpl(opts.statusUrl, { cache: "no-store" });
    if (!r || !r.ok) return null;
    return r.json();
  });

  const readArtifact = opts.readArtifact || (async () => {
    if (!fetchImpl || !opts.artifactUrl) throw new Error("dev_reload: no artifact reader");
    const r = await fetchImpl(opts.artifactUrl, { cache: "no-store" });
    if (!r || !r.ok) throw new Error(`dev_reload: artifact fetch failed (${r ? r.status : "no response"})`);
    return new Uint8Array(await r.arrayBuffer());
  });

  let lastArtifact = opts.initialArtifact ? new Uint8Array(opts.initialArtifact) : null;
  let lastGoodArtifact = lastArtifact;
  let lastRev = opts.initialRev === undefined ? null : opts.initialRev;
  let lastStatus = null;
  let lastGoodWgsl = null;
  let lastWgslError = null;
  let lastError = null;
  let reloadCount = 0;

  function sameBytes(a, b) {
    if (!a || !b || a.length !== b.length) return false;
    for (let i = 0; i < a.length; i++) if (a[i] !== b[i]) return false;
    return true;
  }

  function applyArtifact(cartBytes) {
    const u8 = cartBytes instanceof Uint8Array ? new Uint8Array(cartBytes) : new Uint8Array(cartBytes);
    if (lastArtifact && sameBytes(u8, lastArtifact)) {
      return { applied: false, reason: "unchanged", preserved: 1, bytes: u8.length };
    }
    if (!host || typeof host.reloadArtifact !== "function") {
      throw new Error("dev_reload: host.reloadArtifact is missing");
    }
    const rc = host.reloadArtifact(u8);
    if (rc === 1 || rc === true) {
      lastArtifact = u8;
      lastGoodArtifact = u8;
      reloadCount += 1;
      lastError = null;
      return { applied: true, preserved: 1, bytes: u8.length };
    }
    // Rejected swap: put the last good cartridge back and keep it live.
    if (lastGoodArtifact) host.reloadArtifact(lastGoodArtifact);
    lastError = `E_HOT_SWAP: hot_swap returned ${rc}`;
    return { applied: false, preserved: rc, error: lastError, bytes: u8.length };
  }

  function applyStatus(status) {
    if (!status) return null;
    lastStatus = status;
    if (status.wgsl_present) {
      if (status.wgsl_ok) {
        lastWgslError = null;
        lastGoodWgsl = {
          hash: status.wgsl_live_hash || status.wgsl_hash,
          hashSource: status.wgsl_hash,
          ms: status.wgsl_ms,
          name: status.wgsl_name,
          live: status.wgsl_live,
        };
      } else {
        lastWgslError = status.wgsl_error || "E_WGSL_UNKNOWN";
      }
    }
    return {
      rev: status.rev,
      artifactBytes: status.artifact_bytes,
      buildMs: status.build_ms,
      buildError: status.error || "",
      wgslPresent: !!status.wgsl_present,
      wgslOk: !!status.wgsl_ok,
      wgslMs: status.wgsl_ms,
      wgslError: lastWgslError,
      lastGoodWgslHash: status.last_good_wgsl_hash || (lastGoodWgsl ? lastGoodWgsl.hash : ""),
      liveWgslHash: status.wgsl_live_hash || "",
    };
  }

  async function pollOnce() {
    let status = null;
    try {
      status = await readStatus();
    } catch (_e) {
      return null;
    }
    if (!status) return null;
    const info = applyStatus(status);
    let applied = null;
    if (lastRev === null || status.rev !== lastRev) {
      const bytes = await readArtifact();
      applied = applyArtifact(bytes);
      lastRev = status.rev;
    }
    return { status: info, applied };
  }

  return {
    pollOnce,
    applyStatus,
    applyArtifact,
    get lastArtifact() { return lastArtifact; },
    get lastGoodArtifact() { return lastGoodArtifact; },
    get lastGoodWgsl() { return lastGoodWgsl; },
    get lastWgslError() { return lastWgslError; },
    get lastError() { return lastError; },
    get lastStatus() { return lastStatus; },
    get lastRev() { return lastRev; },
    get reloadCount() { return reloadCount; },
  };
}
