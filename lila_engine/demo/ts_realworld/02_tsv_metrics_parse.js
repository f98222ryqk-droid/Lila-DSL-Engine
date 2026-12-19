// expect: TSV=10
function sumColumn(tsv, idx) {
  const lines = tsv.trim().split("\n");
  let total = 0;
  for (const line of lines) {
    const cells = line.split("\t");
    total += Number(cells[idx]);
  }
  return total;
}
const metric = sumColumn("10\t2.5\n20\t4.5\n30\t3.0", 1);
localStorage.setItem("probe_out", "TSV=" + String(metric));
