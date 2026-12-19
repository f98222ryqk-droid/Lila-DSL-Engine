// expect: bolt|2|3
const stock = [
  { sku: "nut", qty: 5 },
  { sku: "bolt", qty: 0 },
  { sku: "washer", qty: 9 }
];
const empty = stock.find(item => item.qty === 0);
const washerIdx = stock.findIndex(item => item.sku === "washer");
localStorage.setItem("probe_out", empty.sku + "|" + String(washerIdx) + "|" + String(stock.length));
