// expect: 19
const quantities = [3, 5, 2];
let total = 0;
quantities.forEach((q, idx) => {
  total += q * (idx + 1);
});
localStorage.setItem("probe_out", String(total));
