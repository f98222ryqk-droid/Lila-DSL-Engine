// Q10 finding 2 (FIXED): an f32 value assigned into a fixed array cell used to
// emit `arr[0] = a;` and die at the lowered-text stage. The cell is `fixed`,
// so the number gets the fixed cast: `arr[0] = fixed(a);`.
let a = 2.5;
const arr = [1.0, 0.0, 0.0, 0.0];
function update() { arr[0] = a; }
