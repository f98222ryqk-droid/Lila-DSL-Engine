// expect: ada|dark|10
const state = {
  user: { name: "ada", prefs: { theme: "dark" } },
  scores: [10, 20]
};
const { user: { name, prefs: { theme } }, scores: [top] } = state;
localStorage.setItem("probe_out", `${name}|${theme}|${String(top)}`);
