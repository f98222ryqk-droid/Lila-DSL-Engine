// expect: 60480
let acc = 1;
for (let i = 1; i <= 6; i++) {
  acc = Math.imul(acc, i + 3) >>> 0;
}
localStorage.setItem("probe_out", String(acc));
