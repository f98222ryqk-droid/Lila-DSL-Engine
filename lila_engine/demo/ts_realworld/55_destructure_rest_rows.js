// expect: first|2|1
function splitHead(list) {
  const [head, ...tail] = list;
  const { id, ...rest } = { id: 1, a: 2, b: 3 };
  return `${String(head)}|${String(tail.length)}|${String(id)}`;
}
localStorage.setItem("probe_out", splitHead(["first", "second", "third"]));
