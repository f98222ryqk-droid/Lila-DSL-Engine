// expect: 8080|0
const service = { config() { return { port: 8080 }; } };
const empty = {};
const port = service?.config?.()?.port;
const fallback = empty?.config?.()?.port ?? 0;
localStorage.setItem("probe_out", String(port) + "|" + String(fallback));
