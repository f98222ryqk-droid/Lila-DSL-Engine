// expect: 31,28,32,0
const vals = [1, 8, 0, 4294967295];
const widths = vals.map(v => String(Math.clz32(v)));
localStorage.setItem("probe_out", widths.join(","));
