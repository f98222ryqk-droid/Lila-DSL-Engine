// expect: -2
function parseAll(csv) {
  const out = [];
  for (const raw of csv.split(",")) {
    const n = Number(raw);
    if (n < 0) throw n;
    out.push(n);
  }
  return out;
}
let total = 0;
try {
  total = parseAll("4,-2,9").reduce((a, b) => a + b, 0);
} catch (e) {
  total = Number(e);
}
localStorage.setItem("probe_out", String(total));
