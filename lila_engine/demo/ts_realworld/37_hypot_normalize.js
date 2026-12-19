// expect: 10:60:-1
const x = 6, y = 8;
const len = Math.hypot(x, y);
const percent = Math.trunc(x / len * 100);
const dir = Math.sign(-3);
localStorage.setItem("probe_out", String(len) + ":" + String(percent) + ":" + String(dir));
