// expect: COFFEE x3 = $7.5
function receipt(item, qty, price) {
  return `${item.toUpperCase()} x${qty} = $${String(qty * price)}`;
}
localStorage.setItem("probe_out", receipt("coffee", 3, 2.5));
