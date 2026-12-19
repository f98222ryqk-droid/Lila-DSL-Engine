// expect: 13
function cartTotal(spec) {
  let total = 0;
  for (const item of spec.split(";")) {
    if (item.length === 0) continue;
    const pair = item.split(":");
    total += parseInt(pair[0], 10) * parseFloat(pair[1]);
  }
  return total;
}
localStorage.setItem("probe_out", String(cartTotal("2:1.25;4:2.5;1:0.5")));
