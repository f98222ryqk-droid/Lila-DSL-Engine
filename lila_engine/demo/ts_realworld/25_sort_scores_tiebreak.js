// expect: cy,bob,di,ada
const rows = [
  { name: "ada", score: 10, id: 3 },
  { name: "bob", score: 10, id: 1 },
  { name: "cy", score: 12, id: 2 },
  { name: "di", score: 10, id: 2 }
];
rows.sort((a, b) => {
  if (a.score !== b.score) return b.score - a.score;
  return a.id - b.id;
});
localStorage.setItem("probe_out", rows.map(r => r.name).join(","));
