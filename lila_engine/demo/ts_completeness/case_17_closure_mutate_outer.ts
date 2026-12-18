// expect: 13
let out = 0.0;
function outer() { let x = 5.0; function bump() { x = x + 4.0; } bump(); bump(); return x; }
function update() { out = outer(); }
