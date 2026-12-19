// expect: 1|2|3
const left = new Set(["a", "b", "c"]);
const right = new Set(["b", "c", "d"]);
let onlyLeft = 0, common = 0;
for (const key of left) {
  if (right.has(key)) common++;
  else onlyLeft++;
}
localStorage.setItem("probe_out", String(onlyLeft) + "|" + String(common) + "|" + String(right.size));
