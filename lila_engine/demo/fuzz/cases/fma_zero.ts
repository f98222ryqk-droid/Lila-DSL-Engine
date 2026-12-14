// Q10 finding 3 (FIXED): the fused-multiply-add path synthesised its zero as a
// bare `0`, which lowers as an INTEGER cell — `Int - F32` is a checker error.
// The zero must be spelled `f32(0.0)`.
let c = 1.5;
let x = 2.5;
function update() { c = c + Math.floor(Math.min(64.0, x) * 0.0 - x); }
