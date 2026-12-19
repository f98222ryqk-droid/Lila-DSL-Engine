// expect: FF:11111111:ff
function codeLabel(n) {
  return n.toString(16).toUpperCase() + ":" + n.toString(2);
}
const n = 255;
localStorage.setItem("probe_out", codeLabel(n) + ":" + n.toString(16));
