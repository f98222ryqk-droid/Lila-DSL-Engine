// expect: bolt:2|widget:3|18
function csvReport(csv) {
  const rows = csv.trim().split("\n").map(line => line.split(","));
  const items = rows.map(cols => ({ sku: cols[0], qty: Number(cols[1]), price: parseFloat(cols[2]) }));
  const low = items.filter(it => it.qty <= 2).sort((a, b) => a.sku < b.sku ? -1 : 1);
  const value = items.reduce((acc, it) => acc + it.qty * it.price, 0);
  return low[0].sku + ":" + String(low[0].qty) + "|" + items[0].sku + ":" + String(items[0].qty) + "|" + String(value);
}
const report = csvReport("widget,3,2\nbolt,2,6\n");
localStorage.setItem("probe_out", report);
