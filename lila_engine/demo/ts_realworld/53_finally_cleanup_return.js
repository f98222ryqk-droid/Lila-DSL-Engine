// expect: ok:ok|done
let log = "";
function finish(ok) {
  try {
    if (!ok) throw "fail";
    log += "ok";
    return log;
  } catch (e) {
    log += "caught";
    return log;
  } finally {
    log += "|done";
  }
}
const result = finish(true);
localStorage.setItem("probe_out", result + ":" + log);
