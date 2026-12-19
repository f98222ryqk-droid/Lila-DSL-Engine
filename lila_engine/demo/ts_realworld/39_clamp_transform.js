// expect: 10|0|4
function clamp(v, lo, hi) {
  const t = Math.trunc(v);
  if (t < lo) return lo;
  if (t > hi) return hi;
  return t;
}
const parts = [clamp(12.9, 0, 10), clamp(-3.2, 0, 10), clamp(4.9, 0, 10)];
localStorage.setItem("probe_out", parts.map(v => String(v)).join("|"));
