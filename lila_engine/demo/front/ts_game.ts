// demo/front/ts_game.ts — a small game in ordinary TypeScript.
//
// It uses the things a TS developer writes in the first ten minutes:
//   * a player class with fields, a constructor and methods (one flat
//     instance: globals + helpers, no `this` in the cartridge)
//   * a bullet class whose `fall()` method is called through an entity
//     (`e.fall()` -> `Bullet_fall(e)`)
//   * a module-level const record (`config.gravity` -> `config_gravity`)
//   * a module-level array literal and a local array literal
//   * an arrow function used as a small helper, plus a plain function
//   * for-of over an array, Math.min/max/abs, spawn, kill, draw
//
//   lilac front demo/front/ts_game.ts --emit-lila
//   lilac build demo/front/ts_game.ts

Lila.game({ title: "TS GAME", width: 96, height: 64, wrap: false });
Lila.style({ name: "main", light: [0.30, 0.62, 0.85], quantize: 24 });
Lila.render({ prims: [["glow", "orbs", 64], ["box", "shots", 32]], maxPrims: 128 });
Lila.textSource("hud", "SCORE");

const config = { gravity: 0.02, cooldown: 8 };
const lanes = [8.0, 24.0, 40.0, 56.0, 72.0, 88.0];

let score = 0;
let cooldown = 0;

class Player {
    x: number = 48;
    y: number = 52;
    hp: number = 3;
    speed: number = 1.5;

    constructor(x: number, y: number) {
        this.x = x;
        this.y = y;
    }

    step() {
        if (Lila.key("left")) this.x -= this.speed;
        if (Lila.key("right")) this.x += this.speed;
    }

    hurt(n: number) {
        this.hp -= n;
        if (this.hp < 0) this.hp = 0;
    }
}

class Bullet {
    x: number = 0;
    y: number = 0;
    vx: number = 0;
    vy: number = -3;
    ttl: number = 90;

    fall() {
        this.vy = this.vy + config.gravity;
        this.ttl -= 1;
    }
}

const player = new Player(48, 52);

// a plain function: a helper in the cartridge
function clamp(v: number, lo: number, hi: number) {
    return Math.min(Math.max(v, lo), hi);
}

function fire(lane: number) {
    Lila.spawn(Bullet, { x: lane, y: player.y - 8 });
    cooldown = config.cooldown;
}

function init() {
    Lila.spawn(Bullet, { x: player.x, y: 8 });
}

function update() {
    player.step();
    player.x = clamp(player.x, 8, 88);

    if (cooldown > 0) cooldown -= 1;

    // a local fixed array: three lane offsets for this frame
    const offsets = [-4.0, 0.0, 4.0];
    let spread = 0.0;
    for (const o of offsets) {
        spread += o;
    }

    // the nearest lane to the player
    let lane = lanes[0];
    for (const l of lanes) {
        if (Math.abs(l - player.x) < Math.abs(lane - player.x)) {
            lane = l;
        }
    }

    if (Lila.key("fire") && cooldown === 0) {
        fire(lane + spread);
    }
}

function update(e: Bullet) {
    e.fall();
    if (e.ttl <= 0) {
        Lila.kill(e);
        score += 1;
    } else if (e.y < 0) {
        Lila.kill(e);
        player.hurt(1);
    }
}

function draw() {
    Lila.drawq("orbs", player.x, player.y, 0.0, 2.0, 0, 0x66CCFFFF);
    Lila.text("hud", 2, 2, 0x88AAFF);
    Lila.num(score, 2, 10, 0xFFFFFF);
}

function draw(e: Bullet) {
    Lila.drawq("shots", e.x, e.y, 0.0, 1.0, 0, 0xFFFF66FF);
}
