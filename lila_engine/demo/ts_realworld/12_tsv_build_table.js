// expect: TSV=30|ROWS=3
const rows = [["name", "score"], ["ada", "10"], ["bob", "20"]];
const tsv = rows.map(r => r.join("\t")).join("\n");
const parsed = tsv.trim().split("\n").map(line => line.split("\t"));
const total = parsed.slice(1).reduce((acc, cols) => acc + Number(cols[1]), 0);
localStorage.setItem("probe_out", "TSV=" + String(total) + "|ROWS=" + String(parsed.length));
