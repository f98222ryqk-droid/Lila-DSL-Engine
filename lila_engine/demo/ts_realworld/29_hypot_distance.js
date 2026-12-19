// expect: 5
function distance(x1, y1, x2, y2) {
  return Math.hypot(x2 - x1, y2 - y1);
}
localStorage.setItem("probe_out", String(distance(1, 2, 4, 6)));
