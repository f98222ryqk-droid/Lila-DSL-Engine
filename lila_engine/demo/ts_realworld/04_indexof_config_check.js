// expect: off|missing|true
function flagValue(cfg, key) {
  const needle = key + "=";
  const at = cfg.indexOf(needle);
  if (at < 0) return "missing";
  const rest = cfg.slice(at + needle.length);
  const end = rest.indexOf(";");
  return end < 0 ? rest : rest.slice(0, end);
}
const cfg = "cache=on;debug=off;trace=on";
localStorage.setItem("probe_out",
  flagValue(cfg, "debug") + "|" + flagValue(cfg, "metrics") + "|" +
  String(cfg.includes("trace=on")));
