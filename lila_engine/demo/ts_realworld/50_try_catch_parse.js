// expect: 42|-1
function parseCount(text) {
  try {
    const n = parseInt(text, 10);
    if (n !== n) throw "bad";
    return n;
  } catch (e) {
    return -1;
  }
}
localStorage.setItem("probe_out", String(parseCount("42")) + "|" + String(parseCount("x")));
