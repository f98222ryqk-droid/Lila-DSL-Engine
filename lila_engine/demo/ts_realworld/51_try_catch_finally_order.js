// expect: try,catch7,finally,after
const steps = [];
function run() {
  try {
    steps.push("try");
    throw 7;
  } catch (e) {
    steps.push("catch" + String(e));
  } finally {
    steps.push("finally");
  }
  steps.push("after");
  return steps.join(",");
}
localStorage.setItem("probe_out", run());
