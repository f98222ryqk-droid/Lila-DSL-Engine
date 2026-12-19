// expect: 10|27|8
const vals = [Math.imul(3, 4) - 2, Math.clz32(16), Math.trunc(Math.fround(8.9))];
localStorage.setItem("probe_out", vals.map(v => String(v)).join("|"));
