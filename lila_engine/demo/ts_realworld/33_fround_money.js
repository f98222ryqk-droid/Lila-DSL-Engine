// expect: 3.75|false
const a = Math.fround(1.5);
const b = Math.fround(2.25);
const rounded = Math.fround(1.23456789);
localStorage.setItem("probe_out", String(a + b) + "|" + String(rounded !== 1.23456789));
