// demo/front/ts_entity.ts — a class used as a POOLED ENTITY.
//
// Same `class` syntax as ts_class.ts, but nothing constructs it: the game
// spawns rows with Lila.spawn, so the class becomes `entity Bullet` and the
// per-row behaviour lives in `function update(e: Bullet)` / `draw(e)`.
// A class with fields + spawn is an entity; a class with `new` is a flat
// instance (globals + helpers). The two mappings never mix.

Lila.game({ title: "TS BULLETS", width: 96, height: 64, wrap: false });
Lila.style({ name: "main", light: [0.30, 0.62, 0.85], quantize: 24 });
Lila.render({ prims: [["glow", "dots", 32]], maxPrims: 32 });

class Bullet {
    x: number = 48;
    y: number = 32;
    vx: number = 0;
    vy: number = -1.5;
    ttl: number = 60;
}

function init() {
    Lila.spawn(Bullet, { x: 48.0, y: 32.0 });
}

function update(e: Bullet) {
    e.ttl -= 1;
    if (e.ttl <= 0) {
        Lila.kill(e);
    }
}

function draw(e: Bullet) {
    Lila.drawq("dots", e.x, e.y, 0.0, 1.0, 0, 0xFFFFFFFF);
}
