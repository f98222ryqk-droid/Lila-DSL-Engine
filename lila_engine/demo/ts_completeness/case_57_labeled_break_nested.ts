// expect: 12
let out = 0.0;
function update() { outer: for (let a = 0; a < 5; a++) { for (let b = 0; b < 5; b++) { if (a == 2.0 && b == 1.0) { break outer; } if (a < 2.0) { out += 1.0; } } } out += 2.0; }
