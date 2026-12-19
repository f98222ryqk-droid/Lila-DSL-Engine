// expect: 108|18
const nums = [4, 8, 15, 16, 23, 42];
const sum = nums.reduce((acc, v) => acc + v, 0);
localStorage.setItem("probe_out", String(sum) + "|" + String(sum / nums.length));
