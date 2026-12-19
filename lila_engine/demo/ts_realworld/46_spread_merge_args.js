// expect: 1,2,4,5|6
function add3(a, b, c) {
  return a + b + c;
}
const base = [1, 2];
const all = [...base, 3];
const merged = [...base, ...[4, 5]];
localStorage.setItem("probe_out", merged.join(",") + "|" + String(add3(...all)));
