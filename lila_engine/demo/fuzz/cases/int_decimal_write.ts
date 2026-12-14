// Q10 finding 1 (open law, now named): a write that narrows a decimal into an
// integer global is rejected by LAW 2 at the host line — never silently
// truncated, and never a lowered-text error from a line the author did not write.
//   lilac front demo/fuzz/cases/int_decimal_write.ts
//   error[law-2/numbers]: global `n` is an integer (u16) but this write
//   produces a decimal — LILA never narrows a decimal into an integer silently
let n = 0;
function update() { n = n - 1.5; }
