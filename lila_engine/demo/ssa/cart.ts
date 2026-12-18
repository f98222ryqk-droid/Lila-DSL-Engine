// demo/ssa/cart.ts — the LILA-SSA proof pair (Slice 1).
// Same game as demo/ssa/cart.lila, authored in TypeScript: the TS front
// lowers this to the identical .lila program, so both inputs must produce
// identical LILA-SSA bytes, identical .libyte bytes and identical AOT output.
Lila.game({ title: "SSA PAIR", width: 64, height: 64, wrap: false });
Lila.render({ prims: [["glow", "dots", 16]], maxPrims: 16 });

class Dot {
    x: number = 8;
    y: number = 8;
    vx: number = 0.5;
    ttl: number = 90;
}

let count: number = 0;

function init() {
    Lila.spawn(Dot, { x: 8, y: 8 });
}

function update() {
    count = count + 1;
    if (count > 10) { count = 0; }
}

function update(e: Dot) {
    e.x = e.x + e.vx;
    e.ttl = e.ttl - 1;
    if (e.ttl <= 0) { Lila.kill(e); }
}

function draw(e: Dot) {
    Lila.drawq("dots", e.x, e.y, 0, 1, 0, 0xFFFFFFFF);
}
