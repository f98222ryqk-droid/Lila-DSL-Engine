// expect: 12
let out = 0.0;
function update() { outer: for (let a = 0; a < 4; a++) { for (let b = 0; b < 4; b++) { if (b == 2.0) { continue outer; } if (a < 2.0) { out += 2.0; } } } out += 4.0; }
