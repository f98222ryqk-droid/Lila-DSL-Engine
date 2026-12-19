// expect: 4294967295|3000000000|5
const neg = -1;
const a = neg >>> 0;
const b = 3000000000 >>> 0;
const c = 5 >>> 0;
localStorage.setItem("probe_out", String(a) + "|" + String(b) + "|" + String(c));
