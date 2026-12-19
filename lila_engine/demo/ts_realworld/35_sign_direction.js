// expect: -1,0,1
const vals = [-5, 0, 5];
localStorage.setItem("probe_out", vals.map(v => String(Math.sign(v))).join(","));
