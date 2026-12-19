// expect: food:15|travel:20|35
const entries = [
  { cat: "food", amount: "10" },
  { cat: "travel", amount: "20" },
  { cat: "food", amount: "5" }
];
const totals = new Map();
for (const entry of entries) {
  const amount = Number(entry.amount);
  const prev = totals.get(entry.cat);
  totals.set(entry.cat, prev === undefined ? amount : Number(prev) + amount);
}
const output = `${totals.get("food") + ":" + totals.get("food")}`;
localStorage.setItem("probe_out",
  "food:" + String(totals.get("food")) + "|travel:" + String(totals.get("travel")) + "|" +
  String(totals.get("food") + totals.get("travel")));
