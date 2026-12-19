// expect: false|false|true
const orders = [
  { qty: 2, paid: true },
  { qty: 0, paid: true },
  { qty: 4, paid: true }
];
const anyUnpaid = orders.some(o => !o.paid);
const allPositive = orders.every(o => o.qty > 0);
const allPaid = orders.every(o => o.paid);
localStorage.setItem("probe_out",
  String(anyUnpaid) + "|" + String(allPositive) + "|" + String(allPaid));
