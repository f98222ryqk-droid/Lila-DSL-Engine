// expect: 24
class Item { v: number = 0.0; constructor(v: number) { this.v = v; } score(): number { return this.v * 2.0; } }
let out = 0.0;
function update() { const a = [new Item(3.0), new Item(4.0), new Item(5.0)]; for (const it of a) { out += it.score(); } }
