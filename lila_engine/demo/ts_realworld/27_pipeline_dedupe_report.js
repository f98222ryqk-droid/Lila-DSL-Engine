// expect: 1+2+3=6
const raw = ["3", "1", "3", "2", "1"];
const seen = new Set();
for (const item of raw) seen.add(Number(item));
const unique = [];
for (const id of seen) unique.push(id);
unique.sort((a, b) => a - b);
const total = unique.reduce((acc, v) => acc + v, 0);
localStorage.setItem("probe_out", unique.join("+") + "=" + String(total));
