// expect: localhost:8080:3
const cfg = { host: "localhost", port: 8080 };
const { host, port = 3000, retries = 3 } = cfg;
localStorage.setItem("probe_out", `${host}:${port}:${retries}`);
