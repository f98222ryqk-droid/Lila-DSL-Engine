// expect: 1,3,2,5,4
const records = [
  { id: 4, group: 2, score: 5 },
  { id: 1, group: 1, score: 9 },
  { id: 3, group: 1, score: 9 },
  { id: 2, group: 1, score: 7 },
  { id: 5, group: 2, score: 8 }
];
records.sort((a, b) => {
  if (a.group !== b.group) return a.group - b.group;
  if (a.score !== b.score) return b.score - a.score;
  return a.id - b.id;
});
localStorage.setItem("probe_out", records.map(r => String(r.id)).join(","));
