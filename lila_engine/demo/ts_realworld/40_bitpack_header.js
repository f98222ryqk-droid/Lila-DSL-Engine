// expect: 544212178|3
const BIT28 = 1 << 28;
function packHeader(version, kind, len) {
  return (version * BIT28 + kind * 1048576 + len) >>> 0;
}
const packed = packHeader(2, 7, 1234);
const leading = Math.clz32(packHeader(1, 0, 0));
localStorage.setItem("probe_out", String(packed) + "|" + String(leading));
