// expect: 9
let out = 0.0;
function update() { for (let i = 0; i < 4; i++) { switch (i) { case 2.0: continue; default: out += 2.0; } out += 1.0; } }
