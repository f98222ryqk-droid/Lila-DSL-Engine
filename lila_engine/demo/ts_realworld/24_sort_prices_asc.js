// expect: 1,2,5,7,9
const prices = [9, 2, 7, 1, 5];
const sorted = prices.slice().sort((a, b) => a - b);
localStorage.setItem("probe_out", sorted.join(","));
