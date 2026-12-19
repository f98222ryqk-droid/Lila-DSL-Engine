// expect: 1456420779
function checksum(values) {
  let h = 2166136261 >>> 0;
  for (const v of values) {
    h = (Math.imul(h ^ (v >>> 0), 16777619)) >>> 0;
  }
  return h;
}
localStorage.setItem("probe_out", String(checksum([1, 2, 3])));
