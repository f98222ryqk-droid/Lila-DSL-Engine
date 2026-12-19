// expect: -2,2,0,0
const vals = [-2.7, 2.7, -0.4, 0.4];
localStorage.setItem("probe_out", vals.map(v => String(Math.trunc(v))).join(","));
