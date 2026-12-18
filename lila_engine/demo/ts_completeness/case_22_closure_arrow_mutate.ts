// expect: 28
let out = 0.0;
function outer() { let acc = 3.0; const add = (v: number) => { acc = acc + v; return acc; }; return add(2.0) + add(4.0) + add(5.0); }
function update() { out = outer(); }
