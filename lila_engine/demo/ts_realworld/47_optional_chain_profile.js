// expect: ada|true
const filled = { profile: { name: "ada" } };
const empty = {};
const name = filled?.profile?.name;
const missing = empty?.profile?.name;
localStorage.setItem("probe_out", name + "|" + String(missing === undefined));
