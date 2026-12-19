// expect: 443-9000:17523
function parsePorts(spec) {
  const parts = spec.split(",");
  let lo = 99999, hi = -1, sum = 0;
  for (const p of parts) {
    const port = parseInt(p.trim(), 10);
    if (port < lo) lo = port;
    if (port > hi) hi = port;
    sum += port;
  }
  return `${lo}-${hi}:${sum}`;
}
localStorage.setItem("probe_out", parsePorts(" 8080 , 443, 9000 "));
