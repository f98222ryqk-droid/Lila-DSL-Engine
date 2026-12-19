// expect: cart:6
function sum(...nums) {
  let total = 0;
  for (const n of nums) total += n;
  return total;
}
function cartLabel(name, ...values) {
  return `${name}:${sum(...values)}`;
}
localStorage.setItem("probe_out", cartLabel("cart", 1, 2, 3));
