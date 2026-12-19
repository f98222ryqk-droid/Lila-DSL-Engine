// expect: 8080|cache|5
const raw = '{"server":{"port":null},"flags":{"cache":true},"retries":5}';
const cfg = JSON.parse(raw);
const port = cfg.server?.port ?? 8080;
const cache = cfg.flags?.cache ? "cache" : "nocache";
const retries = cfg.retries ?? 1;
localStorage.setItem("probe_out", String(port) + "|" + cache + "|" + String(retries));
