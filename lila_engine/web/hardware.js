// hardware.js — runs the real Lila engine and reports the device hardware.
//
// Used by web/hardware.html as a plain static file: no build step, no server,
// no external URL. Every fetch is relative to this page in web/.
"use strict";

const CART_FILE = "./ui_kit.libyte";
const WASM_FILE = "./lila.wasm";
const FRAMES = 120;
// Pinned from the repo: web/lila.wasm + web/ui_kit.libyte at 120 frames, no
// input and no audio pull (same deterministic path as scripts/wasm_diff.mjs
// and the native runner --state-hash-abi). Gate: scripts/test_hardware_page.sh.
const EXPECTED_HASH = "0x864B4C62684CA0BC";

function roundMs(x) {
  return Math.round(x * 1000) / 1000;
}

function errorText(err) {
  return String(err && err.message ? err.message : err);
}

function classifyDevice(ua, platform, cores, touchPoints) {
  const text = String(ua || "") + " " + String(platform || "");
  const appleMobile =
    /iPhone|iPad|iPod/i.test(ua || "") ||
    (platform === "MacIntel" && Number(touchPoints) > 1);
  if (appleMobile) {
    return {
      label: "Apple ARM64 (iPhone / iPad)",
      guess: false,
      reason: "iPhone/iPad user agent or a touch-capable Mac platform.",
    };
  }
  if (/Macintosh|Mac OS X/i.test(ua || "") || platform === "MacIntel") {
    if ((Number.isFinite(cores) && cores >= 8) || Number(touchPoints) > 0) {
      return {
        label: "Apple Silicon (guess)",
        guess: true,
        reason:
          "Mac platform and the browser hides the CPU. 8 or more logical cores or touch points suggests Apple Silicon.",
      };
    }
    return {
      label: "Intel Mac (guess)",
      guess: true,
      reason:
        "Mac platform and the browser hides the CPU. Fewer than 8 logical cores suggests Intel.",
    };
  }
  if (/arm64|aarch64/i.test(text) || /^arm/i.test(platform || "")) {
    return {
      label: "ARM64",
      guess: false,
      reason: "ARM64 or aarch64 appears in the user agent or platform.",
    };
  }
  if (/x86_64|amd64|Win64|WOW64|Intel/i.test(text)) {
    return {
      label: "Intel / AMD x86-64 (guess)",
      guess: true,
      reason:
        "x86-64 user agent and the browser does not name the CPU vendor.",
    };
  }
  return {
    label: "Something else",
    guess: true,
    reason: "The user agent and platform did not match a known family.",
  };
}

// Pure pin check. The page uses it for the DOM verdict and the gate calls it
// for the green (correct hash) and red (wrong hash) cases.
function evaluateHash(measured, expected) {
  const m = String(measured == null ? "" : measured).trim().toUpperCase();
  const e = String(expected == null ? "" : expected).trim().toUpperCase();
  const pass = /^0X[0-9A-F]{16}$/.test(m) && m === e;
  if (pass) {
    return {
      pass: true,
      label: "PASS",
      color: "green",
      reason: "measured hash equals the pinned hash",
    };
  }
  return {
    pass: false,
    label: "FAIL",
    color: "red",
    reason: "measured hash differs from the pinned hash",
  };
}

function deviceInfo() {
  const nav = window.navigator;
  const scr = window.screen || {};
  const ua = nav.userAgent || "unknown";
  const platform = nav.platform || "unknown";
  const cores = Number.isFinite(nav.hardwareConcurrency)
    ? nav.hardwareConcurrency
    : null;
  const memory = typeof nav.deviceMemory === "number" ? nav.deviceMemory : null;
  const width = Number.isFinite(scr.width) ? scr.width : null;
  const height = Number.isFinite(scr.height) ? scr.height : null;
  const dpr = Number.isFinite(window.devicePixelRatio)
    ? window.devicePixelRatio
    : null;
  const touchPoints = Number.isFinite(nav.maxTouchPoints) ? nav.maxTouchPoints : 0;
  const kind = classifyDevice(ua, platform, cores, touchPoints);
  return {
    userAgent: ua,
    platform,
    hardwareConcurrency: cores,
    deviceMemory: memory,
    screen: {
      width,
      height,
      text: width !== null && height !== null ? width + " x " + height : "unknown",
    },
    devicePixelRatio: dpr,
    maxTouchPoints: touchPoints,
    kind: { label: kind.label, guess: kind.guess, reason: kind.reason },
  };
}

async function graphicsInfo() {
  const webgpu = {
    apiAvailable: false,
    adapterReturned: false,
    isFallbackAdapter: "unknown",
    adapterInfo: { vendor: "", architecture: "", device: "", description: "" },
    limits: null,
    status: "",
  };
  const gpu = navigator.gpu;
  if (!gpu || typeof gpu.requestAdapter !== "function") {
    webgpu.status = "WebGPU API not available in this browser (navigator.gpu missing)";
  } else {
    webgpu.apiAvailable = true;
    try {
      const adapter = await gpu.requestAdapter();
      if (!adapter) {
        webgpu.status = "navigator.gpu.requestAdapter() returned null (no usable WebGPU adapter)";
      } else {
        webgpu.adapterReturned = true;
        const info = adapter.info || {};
        if (typeof adapter.isFallbackAdapter === "boolean") {
          webgpu.isFallbackAdapter = adapter.isFallbackAdapter ? "yes" : "no";
        } else if (typeof info.isFallbackAdapter === "boolean") {
          webgpu.isFallbackAdapter = info.isFallbackAdapter ? "yes" : "no";
        } else {
          webgpu.isFallbackAdapter = "unknown";
        }
        webgpu.adapterInfo = {
          vendor: String(info.vendor || ""),
          architecture: String(info.architecture || ""),
          device: String(info.device || ""),
          description: String(info.description || ""),
        };
        const lim = adapter.limits || {};
        const pick = (name) =>
          typeof lim[name] === "number" ? lim[name] : null;
        webgpu.limits = {
          maxStorageBufferBindingSize: pick("maxStorageBufferBindingSize"),
          maxBufferSize: pick("maxBufferSize"),
          maxComputeWorkgroupStorageSize: pick("maxComputeWorkgroupStorageSize"),
        };
        if (webgpu.isFallbackAdapter === "yes") {
          webgpu.status = "WebGPU adapter returned: fallback adapter (software or virtual GPU)";
        } else if (webgpu.isFallbackAdapter === "no") {
          webgpu.status = "WebGPU adapter returned: hardware adapter (not a fallback adapter)";
        } else {
          webgpu.status = "WebGPU adapter returned; the fallback flag is not exposed";
        }
      }
    } catch (err) {
      webgpu.status = "navigator.gpu.requestAdapter() failed: " + errorText(err);
    }
  }

  const webgl2 = {
    available: false,
    renderer: "",
    vendor: "",
    debugExtension: false,
    status: "",
  };
  try {
    const canvas = document.createElement("canvas");
    const gl = canvas.getContext("webgl2");
    if (!gl) {
      webgl2.status = "WebGL2 is not available in this browser";
    } else {
      webgl2.available = true;
      const ext = gl.getExtension("WEBGL2_debug_renderer_info");
      let renderer;
      let vendor;
      if (ext) {
        webgl2.debugExtension = true;
        renderer = gl.getParameter(ext.UNMASKED_RENDERER_WEBGL);
        vendor = gl.getParameter(ext.UNMASKED_VENDOR_WEBGL);
        webgl2.status = "WEBGL2_debug_renderer_info present";
      } else {
        renderer = gl.getParameter(gl.RENDERER);
        vendor = gl.getParameter(gl.VENDOR);
        webgl2.status =
          "WEBGL2_debug_renderer_info missing; plain RENDERER and VENDOR shown";
      }
      webgl2.renderer = String(renderer || "");
      webgl2.vendor = String(vendor || "");
    }
  } catch (err) {
    webgl2.status = "WebGL2 probe failed: " + errorText(err);
  }

  return { webgpu, webgl2 };
}

async function runCart() {
  const [wasmRes, cartRes] = await Promise.all([
    fetch(WASM_FILE, { cache: "no-store" }),
    fetch(CART_FILE, { cache: "no-store" }),
  ]);
  if (!wasmRes.ok) {
    throw new Error("fetch " + WASM_FILE + " failed: HTTP " + wasmRes.status);
  }
  if (!cartRes.ok) {
    throw new Error("fetch " + CART_FILE + " failed: HTTP " + cartRes.status);
  }
  const wasmBytes = new Uint8Array(await wasmRes.arrayBuffer());
  const cartBytes = new Uint8Array(await cartRes.arrayBuffer());
  const { instance } = await WebAssembly.instantiate(wasmBytes, {});
  const ex = instance.exports;
  const blobPtr = ex.lila_blob_ptr();
  new Uint8Array(ex.memory.buffer, blobPtr, cartBytes.byteLength).set(cartBytes);
  const rc = ex.lila_init(blobPtr, cartBytes.byteLength);
  if (rc !== 0) {
    throw new Error("lila_init failed: rc=" + rc);
  }
  const timesMs = [];
  for (let f = 0; f < FRAMES; f++) {
    const t0 = performance.now();
    ex.lila_frame();
    timesMs.push(performance.now() - t0);
  }
  const hash =
    "0x" +
    BigInt.asUintN(64, BigInt(ex.lila_state_hash()))
      .toString(16)
      .toUpperCase()
      .padStart(16, "0");
  const sorted = timesMs.slice().sort((a, b) => a - b);
  const mean = timesMs.reduce((a, b) => a + b, 0) / timesMs.length;
  const median =
    sorted.length % 2 === 1
      ? sorted[(sorted.length - 1) / 2]
      : (sorted[sorted.length / 2 - 1] + sorted[sorted.length / 2]) / 2;
  const worst = sorted[sorted.length - 1];
  const worstFrame = timesMs.indexOf(worst);
  const verdict = evaluateHash(hash, EXPECTED_HASH);
  return {
    cartFile: CART_FILE.replace(/^\.\//, ""),
    cartSizeBytes: cartBytes.byteLength,
    wasmFile: WASM_FILE.replace(/^\.\//, ""),
    wasmSizeBytes: wasmBytes.byteLength,
    framesRequested: FRAMES,
    frameCount: timesMs.length,
    hash,
    expectedHash: EXPECTED_HASH,
    verdict: {
      pass: verdict.pass,
      label: verdict.label,
      color: verdict.color,
    },
    meanMs: roundMs(mean),
    medianMs: roundMs(median),
    worstMs: roundMs(worst),
    worstFrame,
    timesMs: timesMs.map(roundMs),
  };
}

function setText(id, text) {
  const el = document.getElementById(id);
  if (el) el.textContent = text;
}

function formatNumber(value) {
  if (typeof value !== "number" || !Number.isFinite(value)) return null;
  return value.toLocaleString("en-US") + " (" + value + ")";
}

function renderDevice(device) {
  setText("dev-ua", device.userAgent);
  setText("dev-platform", device.platform);
  setText(
    "dev-cores",
    device.hardwareConcurrency === null
      ? "not available (navigator.hardwareConcurrency absent)"
      : String(device.hardwareConcurrency) + " logical cores (navigator.hardwareConcurrency)"
  );
  setText(
    "dev-memory",
    device.deviceMemory === null
      ? "not available (navigator.deviceMemory absent)"
      : String(device.deviceMemory) + " GB (navigator.deviceMemory, a coarse value)"
  );
  setText(
    "dev-screen",
    device.screen.text === "unknown"
      ? "unknown"
      : device.screen.text + " CSS px (screen.width x screen.height)"
  );
  setText(
    "dev-dpr",
    device.devicePixelRatio === null
      ? "unknown"
      : String(device.devicePixelRatio) + " (window.devicePixelRatio)"
  );
  setText(
    "dev-kind",
    device.kind.label +
      (device.kind.guess ? " — this is a guess. " : ". ") +
      device.kind.reason
  );
}

function renderGraphics(graphics) {
  const gpu = graphics.webgpu;
  setText("gpu-status", gpu.status);
  if (!gpu.apiAvailable) {
    setText("gpu-adapter", "not available (no navigator.gpu)");
    setText("gpu-fallback", "unknown (no WebGPU API)");
  } else if (!gpu.adapterReturned) {
    setText("gpu-adapter", "null (requestAdapter() returned null)");
    setText("gpu-fallback", "unknown (no adapter)");
  } else {
    setText("gpu-adapter", "present");
    setText(
      "gpu-fallback",
      gpu.isFallbackAdapter === "yes"
        ? "yes — fallback adapter"
        : gpu.isFallbackAdapter === "no"
          ? "no — hardware adapter"
          : "unknown — flag not exposed"
    );
  }
  const info = gpu.adapterInfo || {};
  const noAdapter = "not available (no adapter)";
  setText("gpu-vendor", gpu.adapterReturned ? info.vendor || "not reported" : noAdapter);
  setText(
    "gpu-architecture",
    gpu.adapterReturned ? info.architecture || "not reported" : noAdapter
  );
  setText("gpu-device", gpu.adapterReturned ? info.device || "not reported" : noAdapter);
  setText(
    "gpu-description",
    gpu.adapterReturned ? info.description || "not reported" : noAdapter
  );
  const limits = gpu.limits;
  const limitText = (value) => {
    if (!gpu.adapterReturned || !limits) return noAdapter;
    const fmt = formatNumber(value);
    return fmt === null ? "not reported" : fmt;
  };
  setText(
    "gpu-limit-storage",
    limitText(limits ? limits.maxStorageBufferBindingSize : null)
  );
  setText("gpu-limit-buffer", limitText(limits ? limits.maxBufferSize : null));
  setText(
    "gpu-limit-workgroup",
    limitText(limits ? limits.maxComputeWorkgroupStorageSize : null)
  );
  const gl = graphics.webgl2;
  setText("gl-renderer", gl.available ? gl.renderer || "not reported" : "not available");
  setText("gl-vendor", gl.available ? gl.vendor || "not reported" : "not available");
  setText("gl-status", gl.status);
}

function renderCart(cart, error) {
  if (!cart) {
    setText("cart-hash", "not measured");
    const verdictEl = document.getElementById("hash-verdict");
    if (verdictEl) {
      verdictEl.textContent = "FAIL";
      verdictEl.className = "verdict fail";
      verdictEl.dataset.pass = "false";
    }
    setText("cart-expected", EXPECTED_HASH);
    setText("cart-frames", "0 frames (run failed)");
    setText("cart-mean", "not available: " + (error || "cart run failed"));
    setText("cart-median", "not available");
    setText("cart-worst", "not available");
    setText("cart-wasm-size", "not available");
    setText("cart-file", CART_FILE.replace(/^\.\//, ""));
    return;
  }
  setText("cart-hash", cart.hash);
  const verdictEl = document.getElementById("hash-verdict");
  if (verdictEl) {
    verdictEl.textContent = cart.verdict.label;
    verdictEl.className = "verdict " + (cart.verdict.pass ? "pass" : "fail");
    verdictEl.dataset.pass = cart.verdict.pass ? "true" : "false";
  }
  setText("cart-expected", cart.expectedHash);
  setText(
    "cart-frames",
    String(cart.frameCount) + " frames (framesRequested=" + cart.framesRequested + ")"
  );
  setText("cart-mean", cart.meanMs.toFixed(3) + " ms");
  setText("cart-median", cart.medianMs.toFixed(3) + " ms");
  setText(
    "cart-worst",
    cart.worstMs.toFixed(3) +
      " ms (frame " +
      (cart.worstFrame + 1) +
      " of " +
      cart.frameCount +
      ")"
  );
  setText(
    "cart-wasm-size",
    cart.wasmSizeBytes.toLocaleString("en-US") + " B (" + cart.wasmSizeBytes + " bytes, " + cart.wasmFile + ")"
  );
  setText(
    "cart-file",
    cart.cartFile + " (" + cart.cartSizeBytes + " bytes)"
  );
}

async function copyReport(json) {
  const status = document.getElementById("copy-status");
  if (status) status.textContent = "copying…";
  try {
    if (navigator.clipboard && typeof navigator.clipboard.writeText === "function") {
      await navigator.clipboard.writeText(json);
      if (status) {
        status.textContent =
          "Copied report JSON to clipboard (" + json.length + " chars).";
      }
      return;
    }
    throw new Error("navigator.clipboard.writeText is not available");
  } catch (err) {
    try {
      const ta = document.createElement("textarea");
      ta.value = json;
      ta.setAttribute("readonly", "");
      ta.style.position = "fixed";
      ta.style.top = "0";
      ta.style.left = "0";
      ta.style.opacity = "0";
      document.body.appendChild(ta);
      ta.select();
      const ok = document.execCommand("copy");
      document.body.removeChild(ta);
      if (ok) {
        if (status) status.textContent = "Copied report JSON with the fallback copy command.";
        return;
      }
    } catch (_err) {
      // fall through to the plain error message
    }
    if (status) {
      status.textContent =
        "Copy failed (" + errorText(err) + "). Select the JSON below and copy it.";
    }
  }
}

async function main() {
  const errors = [];
  let device = null;
  let graphics = null;
  let cart = null;

  try {
    device = deviceInfo();
    renderDevice(device);
  } catch (err) {
    errors.push("device: " + errorText(err));
    setText("dev-kind", "error: " + errorText(err));
  }

  try {
    graphics = await graphicsInfo();
    renderGraphics(graphics);
  } catch (err) {
    errors.push("graphics: " + errorText(err));
    setText("gpu-status", "error: " + errorText(err));
    setText("gl-status", "error: " + errorText(err));
  }

  let cartError = "";
  try {
    cart = await runCart();
  } catch (err) {
    cartError = errorText(err);
    errors.push("cart: " + cartError);
  }
  renderCart(cart, cartError);

  const verdict = cart
    ? cart.verdict
    : { pass: false, label: "FAIL", color: "red" };
  const report = {
    schema: "lila-hardware-report/v1",
    page: "hardware.html",
    capturedAt: new Date().toISOString(),
    device,
    graphics,
    cart,
    verdict: {
      pass: verdict.pass,
      label: verdict.label,
      color: verdict.color,
      measuredHash: cart ? cart.hash : null,
      expectedHash: EXPECTED_HASH,
    },
    errors,
  };
  const json = JSON.stringify(report, null, 2);
  setText("report-json", json);

  const copyBtn = document.getElementById("copy-report");
  if (copyBtn) {
    copyBtn.addEventListener("click", () => {
      void copyReport(json);
    });
  }

  window.HARDWARE_PAGE = {
    EXPECTED_HASH,
    expectedHash: EXPECTED_HASH,
    FRAMES,
    CART_FILE,
    WASM_FILE,
    evaluateHash,
    classifyDevice,
  };
  window.__hardwareReport = report;
  setText("overall-status", errors.length ? "done with errors" : "done");
  window.__hardwareReady = true;
}

if (document.readyState === "loading") {
  document.addEventListener("DOMContentLoaded", () => {
    void main();
  });
} else {
  void main();
}
