// expect: 7
let out = 0.0;
function pair() { let n = 0.0; const inc = () => { n = n + 1.0; return n; }; const get = () => n * 2.0; inc(); inc(); return get() + inc(); }
function update() { out = pair(); }
