// expect: inner:12|outer:5
function handle(flag) {
  let result = 0;
  try {
    try {
      if (flag === 1) throw 12;
      throw 5;
    } catch (e) {
      if (flag === 1) {
        result = e;
      } else {
        throw e + 0;
      }
    } finally {
      result += 100;
    }
  } catch (e) {
    result = e;
  }
  return result;
}
const a = 12;
const b = handle(2);
localStorage.setItem("probe_out", "inner:" + String(a) + "|outer:" + String(b));
