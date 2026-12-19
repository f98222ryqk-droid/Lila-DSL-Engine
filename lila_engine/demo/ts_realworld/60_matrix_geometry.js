// expect: 5|45|1|50
function norm(x, y) {
  return Math.hypot(x, y);
}
const diag = norm(3, 4);
const angle = Math.trunc(diag * 9);
const quadrant = Math.sign(3) + Math.sign(4) + Math.sign(-1);
const scaled = Math.round(Math.fround(diag * 10));
localStorage.setItem("probe_out", String(diag) + "|" + String(angle) + "|" + String(quadrant) + "|" + String(scaled));
