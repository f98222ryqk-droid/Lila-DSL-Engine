// demo/front/ts_spawn.ts — the documented Lila.* surface: interface state,
// globals, spawn, keys and the render slot. This is the dialect the
// frontend started with; it must keep working.

Lila.game({ title: "TS SHOTS", width: 96, height: 64, wrap: false });
Lila.style({ name: "main", light: [0.30, 0.62, 0.85], quantize: 24 });
Lila.render({ prims: [["glow", "orbs", 64]], maxPrims: 64 });

interface Orb { x: fixed; y: fixed; r: fixed; }

Lila.global({ t: ["u16", 0], hits: ["u16", 0], aim: ["fixed", 48.0] });
Lila.textSource("hud", "HITS");

function init() {
    Lila.spawn(Orb, { x: 8.0, y: 8.0, r: 1.0 });
}

function update() {
    t = t + 1;
    if (t % 12 == 0) {
        Lila.spawn(Orb, { x: aim, y: 4.0, r: 1.0 });
        hits = hits + 1;
    }
    if (Lila.key("left")) { aim = aim - 1.0; }
    if (Lila.key("right")) { aim = aim + 1.0; }
}

function draw(e: Orb) {
    Lila.drawq("orbs", e.x, e.y, 0.0, e.r, 0, 0x8844CCFF);
}

function draw() {
    Lila.text("hud", 2, 2, 0x88AAFF);
    Lila.num(hits, 2, 10, 0xFFFFFF);
}
