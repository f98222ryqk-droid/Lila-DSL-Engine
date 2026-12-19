// expect: TOTAL=9
function invoiceTotal(csv) {
  const rows = csv.trim().split("\n");
  let total = 0;
  for (const row of rows) {
    const cols = row.split(",");
    const qty = Number(cols[1]);
    const price = parseFloat(cols[2]);
    total += qty * price;
  }
  return total;
}
const total = invoiceTotal("A,2,1.5\nB,3,2\n");
localStorage.setItem("probe_out", "TOTAL=" + String(total));
