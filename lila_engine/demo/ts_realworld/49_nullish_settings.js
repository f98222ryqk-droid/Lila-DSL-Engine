// expect: 0|localhost|false
const cfg = { port: 0, host: null };
const port = cfg.port ?? 8080;
const host = cfg.host ?? "localhost";
const disabled = false ?? true;
localStorage.setItem("probe_out", String(port) + "|" + host + "|" + String(disabled));
