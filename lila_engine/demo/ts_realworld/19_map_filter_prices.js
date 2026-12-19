// expect: 4,10,16
const prices = [2, 5, 8, 11, 14];
const choices = prices.map(p => p * 2).filter(p => p <= 16);
localStorage.setItem("probe_out", choices.join(","));
