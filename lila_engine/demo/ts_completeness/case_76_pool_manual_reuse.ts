// expect: 10
let out = 0.0;
function update() { const free = [1.0, 2.0, 3.0]; const used = []; used.push(free.pop()); used.push(free.pop()); let s = 0.0; for (const v of used) { s += v; } s += free.length; free.push(used.pop()); out = s + free.length + free[1]; }
