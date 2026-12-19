// expect: 3|6|true|false
function uniqueIds(list) {
  const seen = new Set();
  for (const item of list) seen.add(Number(item));
  return seen;
}
const ids = uniqueIds(["3", "1", "3", "2"]);
let sum = 0;
for (const id of ids) sum += id;
localStorage.setItem("probe_out",
  String(ids.size) + "|" + String(sum) + "|" + String(ids.has(3)) + "|" + String(ids.has(9)));
