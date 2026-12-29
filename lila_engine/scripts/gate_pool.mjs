#!/usr/bin/env node
// scripts/gate_pool.mjs — C6 cross-platform gate worker pool.
//
// One command runs the gate battery on Linux, macOS and Windows (with bash on
// PATH, e.g. Git Bash on Windows). Pure Node.js: no bash arrays, mapfile,
// `wait -n`, GNU `timeout`, `date +%s%3N` or `nproc` requirements.
//
// Usage:
//   node scripts/gate_pool.mjs [options] [gate ...]
//
// Options:
//   --dir DIR        discover *.sh gates in DIR (default: scripts/, battery set)
//   --jobs N         parallel workers (default: min(cpus, 4))
//   --timeout SEC    per-gate timeout in seconds (default 1800)
//   --filter REGEX   only gate names matching REGEX
//   --out DIR        output directory (default build/gates/<UTC stamp>)
//   --json FILE      summary JSON path (default <out>/summary.json)
//   --exclusive RE   gate names run one at a time (default: test_lsp.sh,
//                    test_mosaic_hdrp.sh, render_gate.sh)
//   --list           list selected gates and exit
//   --fail-fast      do not start queued gates after the first failure
//   -h, --help       this text
//
// Exit: 0 when every selected gate exits 0; 1 when any gate fails or times
// out; 2 on usage/setup error.
import fs from "node:fs";
import path from "node:path";
import os from "node:os";
import { spawn } from "node:child_process";
import { fileURLToPath } from "node:url";

const SCRIPT_DIR = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(SCRIPT_DIR, "..");
const DEFAULT_DIR = SCRIPT_DIR;
const DEFAULT_EXCLUSIVE = "test_lsp\\.sh|test_mosaic_hdrp\\.sh|render_gate\\.sh";

function usage(code = 0) {
  const text = fs.readFileSync(fileURLToPath(import.meta.url), "utf8");
  const lines = text.split("\n").slice(0, 26).map((l) => l.replace(/^\/\/ ?/, ""));
  console.log(lines.join("\n"));
  process.exit(code);
}

const argv = process.argv.slice(2);
let gateDir = DEFAULT_DIR;
let jobs = Math.min(os.cpus().length || 2, 4);
let timeoutSec = 1800;
let filter = "";
let outDir = "";
let jsonPath = "";
let exclusive = DEFAULT_EXCLUSIVE;
let listOnly = false;
let failFast = false;
const explicit = [];

for (let i = 0; i < argv.length; i++) {
  const a = argv[i];
  const need = () => {
    if (i + 1 >= argv.length) {
      console.error(`gate_pool: ${a} needs a value`);
      process.exit(2);
    }
    return argv[++i];
  };
  if (a === "--dir") gateDir = path.resolve(need());
  else if (a === "--jobs") jobs = Number(need());
  else if (a === "--timeout") timeoutSec = Number(need());
  else if (a === "--filter") filter = need();
  else if (a === "--out") outDir = path.resolve(need());
  else if (a === "--json") jsonPath = path.resolve(need());
  else if (a === "--exclusive") exclusive = need();
  else if (a === "--list") listOnly = true;
  else if (a === "--fail-fast") failFast = true;
  else if (a === "-h" || a === "--help") usage(0);
  else if (a.startsWith("-")) {
    console.error(`gate_pool: unknown option ${a}`);
    process.exit(2);
  } else explicit.push(a);
}

if (!Number.isInteger(jobs) || jobs <= 0) {
  console.error("gate_pool: --jobs must be a positive integer");
  process.exit(2);
}
if (!Number.isFinite(timeoutSec) || timeoutSec <= 0) {
  console.error("gate_pool: --timeout must be a positive number");
  process.exit(2);
}
if (!fs.existsSync(gateDir) || !fs.statSync(gateDir).isDirectory()) {
  console.error(`gate_pool: no such gate dir ${gateDir}`);
  process.exit(2);
}

const BATTERY = [
  /^test_.*\.sh$/,
  /^v.*_negtest\.sh$/,
  /^v59_s.*\.sh$/,
  /^render_gate\.sh$/,
  /^run_diff\.sh$/,
  /^verify\.sh$/,
  /^verify_web\.sh$/,
  /^freeze_goldens\.sh$/,
];

function discover() {
  if (explicit.length) {
    for (const g of explicit) {
      const p = path.isAbsolute(g) ? g : path.join(gateDir, g);
      if (!fs.existsSync(p)) {
        console.error(`gate_pool: no such gate ${g}`);
        process.exit(2);
      }
    }
    return explicit.map((g) => path.basename(g));
  }
  const names = fs
    .readdirSync(gateDir)
    .filter((f) => f.endsWith(".sh") && fs.statSync(path.join(gateDir, f)).isFile());
  const sel = gateDir === DEFAULT_DIR ? names.filter((f) => BATTERY.some((r) => r.test(f))) : names;
  return sel.filter((f) => f !== "run_gates.sh" && f !== "gate_pool.sh");
}

let gates = [...new Set(discover())].sort();
if (filter) {
  const re = new RegExp(filter);
  gates = gates.filter((g) => re.test(g));
}
if (!gates.length) {
  console.error("gate_pool: no gates selected");
  process.exit(2);
}
if (listOnly) {
  for (const g of gates) console.log(g);
  console.error(`gate_pool: ${gates.length} gates`);
  process.exit(0);
}

const exRe = exclusive ? new RegExp(exclusive) : null;
const serialGates = exRe ? gates.filter((g) => exRe.test(g)) : [];
const poolGates = gates.filter((g) => !serialGates.includes(g));

const stamp = new Date().toISOString().replace(/[-:]/g, "").replace(/\..*/, "Z");
outDir = outDir || path.join(ROOT, "build", "gates", stamp);
jsonPath = jsonPath || path.join(outDir, "summary.json");
fs.mkdirSync(path.join(outDir, "logs"), { recursive: true });
fs.mkdirSync(path.join(outDir, "tmp"), { recursive: true });
fs.mkdirSync(path.join(outDir, "gate_tmp"), { recursive: true });

const shell = process.platform === "win32" ? process.env.LILA_BASH || "bash" : "bash";
const startedAt = new Date().toISOString();
const wallStart = performance.now();
const results = [];
let aborted = false;

console.log(`gate_pool: ${gates.length} gates, jobs=${jobs}, timeout=${timeoutSec}s, out=${outDir}`);

function runGate(name) {
  return new Promise((resolve) => {
    const logPath = path.join(outDir, "logs", `${name}.log`);
    const tdir = path.join(outDir, "tmp", name);
    const gtmp = path.join(outDir, "gate_tmp", name);
    fs.mkdirSync(tdir, { recursive: true });
    fs.mkdirSync(gtmp, { recursive: true });
    const fd = fs.openSync(logPath, "w");
    const env = {
      ...process.env,
      TMPDIR: tdir,
      TMP: tdir,
      TEMP: tdir,
      LILA_GATE_TMP: gtmp,
    };
    if (process.platform === "win32" && !env.LILA_BASH && env.PATH && !/bash/i.test(env.PATH)) {
      // Git Bash is usually on PATH as bash.exe; nothing else to prepare here.
    }
    const t0 = performance.now();
    let settled = false;
    let timedOut = false;
    const child = spawn(shell, [path.join(gateDir, name)], {
      cwd: ROOT,
      env,
      stdio: ["ignore", fd, fd],
      detached: process.platform !== "win32",
      windowsHide: true,
    });
    const killTree = () => {
      try {
        if (process.platform === "win32") child.kill("SIGKILL");
        else process.kill(-child.pid, "SIGKILL");
      } catch {
        try {
          child.kill("SIGKILL");
        } catch {}
      }
    };
    const timer = setTimeout(() => {
      timedOut = true;
      killTree();
    }, Math.round(timeoutSec * 1000));
    const finish = (rc, spawnErr) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      try {
        fs.closeSync(fd);
      } catch {}
      const ms = Math.round(performance.now() - t0);
      let status;
      let code = rc;
      if (timedOut) {
        status = "TIMEOUT";
        code = 124;
      } else if (spawnErr) {
        status = "FAIL";
        code = 127;
        try {
          fs.appendFileSync(logPath, `\ngate_pool: spawn failed: ${spawnErr.message}\n`);
        } catch {}
      } else if (rc === 0) status = "PASS";
      else status = "FAIL";
      const rec = { name, status, rc: code, duration_ms: ms, log: logPath };
      results.push(rec);
      if (status === "PASS") console.log(`  PASS   ${name} (${ms}ms)`);
      else {
        console.log(`  ${status.padEnd(6)} ${name} (rc=${code}, ${ms}ms)`);
        if (failFast) aborted = true;
      }
      resolve(rec);
    };
    child.on("error", (e) => finish(1, e));
    child.on("close", (code) => finish(code === null ? 1 : code, null));
  });
}

for (const g of serialGates) {
  if (failFast && aborted) break;
  await runGate(g);
}

let next = 0;
async function worker() {
  while (true) {
    if (failFast && aborted) return;
    const idx = next++;
    if (idx >= poolGates.length) return;
    await runGate(poolGates[idx]);
  }
}
await Promise.all(Array.from({ length: Math.min(jobs, poolGates.length) }, () => worker()));

const wallMs = Math.round(performance.now() - wallStart);
results.sort((a, b) => a.name.localeCompare(b.name));
const passed = results.filter((r) => r.status === "PASS").length;
const failed = results.filter((r) => r.status === "FAIL").length;
const timedout = results.filter((r) => r.status === "TIMEOUT").length;
const sumGateMs = results.reduce((s, r) => s + r.duration_ms, 0);

console.log("");
console.log("== gate summary ==");
for (const r of results) {
  console.log(
    `${r.name.padEnd(42)} ${r.status.padEnd(7)} rc=${String(r.rc).padEnd(3)} ${String(r.duration_ms).padStart(8)}ms`
  );
}
console.log(
  `gate_pool: TOTAL=${results.length} PASS=${passed} FAIL=${failed} TIMEOUT=${timedout} GATE_MS=${sumGateMs} WALL_MS=${wallMs}`
);

const doc = {
  schema: 1,
  started_at: startedAt,
  finished_at: new Date().toISOString(),
  platform: process.platform,
  arch: process.arch,
  node: process.version,
  shell,
  jobs,
  timeout_s: timeoutSec,
  duration_ms: wallMs,
  gate_ms_sum: sumGateMs,
  total: results.length,
  passed,
  failed,
  timeout: timedout,
  selected: gates.length,
  skipped: gates.length - results.length,
  gates: results,
};
fs.mkdirSync(path.dirname(jsonPath), { recursive: true });
fs.writeFileSync(jsonPath, JSON.stringify(doc, null, 2) + "\n");
console.log(`gate_pool: summary -> ${jsonPath}`);
process.exit(failed === 0 && timedout === 0 && results.length === gates.length ? 0 : 1);
