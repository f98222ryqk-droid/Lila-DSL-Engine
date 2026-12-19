// expect: 25,35,31
function retryDelay(ms, attempt = 2, jitter = 5) {
  return ms * attempt + jitter;
}
const out = [retryDelay(10), retryDelay(10, 3), retryDelay(10, 3, 1)];
localStorage.setItem("probe_out", out.map(v => String(v)).join(","));
