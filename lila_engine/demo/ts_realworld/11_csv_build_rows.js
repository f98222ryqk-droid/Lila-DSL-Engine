// expect: 3|true
function buildCsv(rows) {
  const lines = [];
  for (const row of rows) lines.push(row.join(","));
  return lines.join("\n");
}
const csv = buildCsv([["sku", "qty"], ["widget", "4"], ["bolt", "7"]]);
const rowCount = csv.trim().split("\n").length;
localStorage.setItem("probe_out", String(rowCount) + "|" + String(csv.includes("widget")));
