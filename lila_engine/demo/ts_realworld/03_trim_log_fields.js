// expect: INFO:done
function parseLog(line) {
  const trimmed = line.trim();
  const parts = trimmed.split(" ");
  return parts[0] + ":" + parts[parts.length - 1];
}
localStorage.setItem("probe_out", parseLog("  INFO sync done  "));
