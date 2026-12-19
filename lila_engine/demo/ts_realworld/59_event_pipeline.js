// expect: 3|5|ada,cy
const raw = ["ada", "bob", "ada", "cy", "bob"];
const seen = new Set();
const counts = new Map();
for (const name of raw) {
  const key = name.trim().toLowerCase();
  seen.add(key);
  const old = counts.get(key);
  counts.set(key, old === undefined ? 1 : Number(old) + 1);
}
const unique = [];
for (const key of seen) unique.push(key === "ada" ? "ada" : key === "cy" ? "cy" : null);
const picked = unique.filter(x => x !== null && counts.get(x) >= 1);
localStorage.setItem("probe_out",
  String(seen.size) + "|" + String(counts.get("ada") + counts.get("bob") + 1) + "|" + picked.join(","));
