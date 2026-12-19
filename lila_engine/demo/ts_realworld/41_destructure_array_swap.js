// expect: 2|1|9
let a = 1, b = 2;
[a, b] = [b, a];
const [first = a, missing = 9] = [a];
localStorage.setItem("probe_out", String(a) + "|" + String(b) + "|" + String(missing));
