// expect: 3|true|false|3
function cacheRoundTrip() {
  const cache = new Map();
  cache.set("a", 1);
  cache.set("b", 2);
  cache.set("a", 3);
  const hadB = cache.has("b");
  cache.delete("b");
  let sum = 0;
  for (const [k, v] of cache) sum += v;
  return `${String(cache.get("a"))}|${String(hadB)}|${String(cache.has("b"))}|${String(sum)}`;
}
localStorage.setItem("probe_out", cacheRoundTrip());
