// expect: SUM=11.5|STR=42
function numericConfig(vals) {
  let sum = 0;
  for (const v of vals) sum += Number(v);
  return sum;
}
const sum = numericConfig(["12", "3.5", "-4"]);
const label = String(40 + 2);
localStorage.setItem("probe_out", "SUM=" + String(sum) + "|STR=" + label);
