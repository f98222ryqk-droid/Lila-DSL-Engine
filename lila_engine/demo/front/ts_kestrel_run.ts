// demo/front/ts_kestrel_run.ts — Slice 5 second transpiled game cart.
//
// KESTREL RUN: a 64x48 top-down lane shooter, distinct from Turbo Rush.
// Plain JS/TS syntax transpiled through scripts/js_front.mjs (Acorn general
// frontend), using Map, Set, closures, pooled particles, Canvas2D drawing,
// WebAudio oscillator graph, liblila_sim.gridCircle/gridBox spatial queries
// and liblila_sim.astar maze navigation. No engine glue or hand-written
// overrides: liblila_dom_* calls lower to the deterministic DOM_OP selectors.

const TILE = 4.0;
const COLS = 16;
const ROWS = 12;
const PLAYER_Y = 40.0;
const FX = 256.0;

let bgGrad = 0;
let gainNode = 0;
let oscNode = 0;
let bassNode = 0;
let bassGain = 0;
let destNode = 0;
let audioReady = 0;
let frameCount = 0;
let playerX = 32.0;
let fireCool = 0;
let score = 0;

const stats = new Map();
const walls = [];
const enemies = [];
const enemyById = new Map();
const activeIds = new Set();
const hitSet = new Set();
const bullets = [];
const particles = [];
const pos = [];
const rngBox = [7];

const nextRand = () => {
    rngBox[0] = (rngBox[0] * 37 + 11) % 997;
    return rngBox[0] / 997.0;
};

const spawnBurst = (x, y, count, seed, r, g, b) => {
    let made = 0;
    let i = 0;
    while (i < particles.length && made < count) {
        const p = particles[i];
        if (p.life <= 0) {
            const a = nextRand() - 0.5;
            const c = nextRand() - 0.5;
            p.x = x;
            p.y = y;
            p.vx = a * 2.6 + (seed % 3 - 1) * 0.3;
            p.vy = c * 2.2 - 0.4;
            p.life = 18 + (nextRand() * 14);
            p.max = p.life;
            p.r = r;
            p.g = g;
            p.b = b;
            made = made + 1;
        }
        i = i + 1;
    }
};

const fireBullet = (x, y, vx, vy, targetId) => {
    let i = 0;
    while (i < bullets.length) {
        const b = bullets[i];
        if (b.alive == 0) {
            b.alive = 1;
            b.x = x;
            b.y = y;
            b.vx = vx;
            b.vy = vy;
            b.target = targetId;
            b.life = 90;
            return 1;
        }
        i = i + 1;
    }
    return 0;
};

function setupWorld() {
    let i = 0;
    while (i < COLS * ROWS) {
        walls.push(0);
        i = i + 1;
    }
    // four pillar blocks: an open arena with cover for A* paths around
    const px = [4, 5, 10, 11];
    const py = [3, 4, 7, 8];
    let a = 0;
    while (a < 4) {
        let c = 0;
        while (c < 4) {
            walls[py[c] * COLS + px[a]] = 1;
            c = c + 1;
        }
        a = a + 1;
    }
    // spawn cells along the top and upper sides
    const sx = [1, 7, 14, 2, 8, 13];
    const sy = [1, 1, 1, 2, 2, 2];
    i = 0;
    while (i < 6) {
        const e = {
            id: i, x: sx[i] * TILE + 2.0, y: sy[i] * TILE + 2.0,
            vx: 0.0, vy: 0.0, hp: 3, alive: 1, kind: i % 3,
            path: [], pi: 0, replan: i * 3, flash: 0
        };
        enemies.push(e);
        enemyById.set(i, e);
        activeIds.add(i);
        pos.push(0.0);
        pos.push(0.0);
        i = i + 1;
    }
    i = 0;
    while (i < 16) {
        bullets.push({ alive: 0, x: 0.0, y: 0.0, vx: 0.0, vy: 0.0, target: 0, life: 0 });
        i = i + 1;
    }
    i = 0;
    while (i < 80) {
        particles.push({ x: 0.0, y: 0.0, vx: 0.0, vy: 0.0, life: 0.0, max: 1.0, r: 1.0, g: 1.0, b: 1.0 });
        i = i + 1;
    }
    stats.set("hits", 0);
    stats.set("leaks", 0);
    stats.set("shots", 0);
    stats.set("wave", 1);
}

function initAudio() {
    gainNode = liblila_dom_audio.createGain();
    oscNode = liblila_dom_audio.createOscillator();
    bassNode = liblila_dom_audio.createOscillator();
    bassGain = liblila_dom_audio.createGain();
    destNode = liblila_dom_audio.destination();
    liblila_dom_audio.setGain(gainNode, 0.32);
    liblila_dom_audio.setFrequency(oscNode, 330.0);
    liblila_dom_audio.setWaveform(oscNode, 1);
    liblila_dom_audio.setGain(bassGain, 0.22);
    liblila_dom_audio.setFrequency(bassNode, 82.5);
    liblila_dom_audio.setWaveform(bassNode, 0);
    liblila_dom_audio.connect(oscNode, gainNode);
    liblila_dom_audio.connect(gainNode, destNode);
    liblila_dom_audio.connect(bassNode, bassGain);
    liblila_dom_audio.connect(bassGain, destNode);
    liblila_dom_audio.start(oscNode, 0.0);
    liblila_dom_audio.start(bassNode, 0.0);
    bgGrad = liblila_dom_canvas.createLinearGradient(0.0, 0.0, 0.0, 48.0);
    liblila_dom_canvas.addColorStop(bgGrad, 0.0, 0.03, 0.04, 0.14, 1.0);
    liblila_dom_canvas.addColorStop(bgGrad, 0.55, 0.08, 0.05, 0.22, 1.0);
    liblila_dom_canvas.addColorStop(bgGrad, 1.0, 0.02, 0.10, 0.16, 1.0);
}

function updatePlayer() {
    liblila_dom_input.beginFrame();
    let mv = 0.0;
    if (liblila_dom_input.keyDown("left") != 0) { mv = mv - 0.9; }
    if (liblila_dom_input.keyDown("right") != 0) { mv = mv + 0.9; }
    if (liblila_dom_input.touchActive() != 0) {
        const tx = liblila_dom_input.touchX();
        if (tx < playerX - 0.5) { mv = -0.9; }
        if (tx > playerX + 0.5) { mv = 0.9; }
    }
    // deterministic drift when the player gives no input so the attract
    // demo stays alive under a zero input movie
    if (mv == 0.0) {
        mv = 0.16 + (frameCount % 60) * 0.004;
        if ((frameCount % 180) > 120) { mv = -mv; }
    }
    playerX = playerX + mv;
    if (playerX < 4.0) { playerX = 4.0; }
    if (playerX > 60.0) { playerX = 60.0; }
}

function updateEnemies() {
    const ptx = Math.floor(playerX / TILE);
    const pty = Math.floor(PLAYER_Y / TILE);
    let i = 0;
    while (i < enemies.length) {
        const e = enemies[i];
        e.flash = e.flash * 0.5;
        if (e.replan <= 0) {
            let etx = Math.floor(e.x / TILE);
            let ety = Math.floor(e.y / TILE);
            if (etx < 0) { etx = 0; }
            if (etx >= COLS) { etx = COLS - 1; }
            if (ety < 0) { ety = 0; }
            if (ety >= ROWS) { ety = ROWS - 1; }
            let tx = ptx;
            if (tx < 0) { tx = 0; }
            if (tx >= COLS) { tx = COLS - 1; }
            const path = liblila_sim.astar(walls, COLS, ROWS, etx, ety, tx, pty);
            e.path = path;
            e.pi = 0;
            e.replan = 24;
        } else {
            e.replan = e.replan - 1;
        }
        if (e.pi + 1 < e.path.length) {
            const wx = e.path[e.pi] * TILE + 2.0;
            const wy = e.path[e.pi + 1] * TILE + 2.0;
            let dx = wx - e.x;
            let dy = wy - e.y;
            if (dx > 0.6) { e.x = e.x + 0.38; }
            if (dx < -0.6) { e.x = e.x - 0.38; }
            if (dy > 0.6) { e.y = e.y + 0.38; }
            if (dy < -0.6) { e.y = e.y - 0.38; }
            if (dx * dx + dy * dy < 1.1) { e.pi = e.pi + 2; }
        } else {
            // fallback straight drift toward the player column
            if (e.x < playerX - 0.4) { e.x = e.x + 0.3; }
            if (e.x > playerX + 0.4) { e.x = e.x - 0.3; }
            e.y = e.y + 0.35;
        }
        if (e.y > PLAYER_Y - 3.0) {
            // breach: respawn at a top entry cell
            const sx = [1, 7, 14, 2, 8, 13];
            e.x = sx[e.id] * TILE + 2.0;
            e.y = 6.0 + (e.id % 2) * 4.0;
            e.hp = 3;
            e.path = [];
            e.pi = 0;
            e.replan = 0;
            const lv = stats.get("leaks") + 1;
            stats.set("leaks", lv);
            spawnBurst(e.x, 4.0, 6, e.id + lv, 1.0, 0.35, 0.2);
        }
        pos[i * 2] = Math.floor(e.x * FX);
        pos[i * 2 + 1] = Math.floor(e.y * FX);
        i = i + 1;
    }
}

function updateBullets() {
    // gridBox selects enemies in the upper band; the closest column becomes
    // the auto-aim target (or the first live enemy when the band is clear).
    const topBand = liblila_sim.gridBox(pos, 0.0, 0.0, 64.0 * FX, 26.0 * FX);
    let targetId = 0;
    let best = 9999.0;
    let k = 0;
    while (k < topBand.length) {
        const idx = topBand[k];
        const e = enemyById.get(idx);
        if (e != null) {
            let d = e.x - playerX;
            if (d < 0.0) { d = -d; }
            if (d < best) { best = d; targetId = idx; }
        }
        k = k + 1;
    }
    if (topBand.length == 0) {
        targetId = frameCount % 6;
    }
    fireCool = fireCool - 1;
    liblila_dom_input.keyDown("fire");
    if (fireCool <= 0) {
        const te = enemyById.get(targetId);
        let aimx = 0.0;
        if (te != null) { aimx = te.x - playerX; }
        let vx = aimx * 0.045;
        if (vx > 1.25) { vx = 1.25; }
        if (vx < -1.25) { vx = -1.25; }
        if (fireBullet(playerX, PLAYER_Y - 3.0, vx, -1.55, targetId) != 0) {
            stats.set("shots", stats.get("shots") + 1);
            liblila_dom_audio.setFrequency(oscNode, 260.0 + (stats.get("shots") % 8) * 44.0);
            fireCool = 9;
        }
    }
    let i = 0;
    while (i < bullets.length) {
        const b = bullets[i];
        if (b.alive != 0) {
            const e = enemyById.get(b.target);
            if (e != null) {
                b.vx = b.vx + (e.x - b.x) * 0.012;
                if (b.vx > 1.6) { b.vx = 1.6; }
                if (b.vx < -1.6) { b.vx = -1.6; }
            }
            b.x = b.x + b.vx;
            b.y = b.y + b.vy;
            b.life = b.life - 1;
            if (b.life <= 0 || b.y < 1.0) {
                b.alive = 0;
            } else {
                const got = liblila_sim.gridCircle(pos, Math.floor(b.x * FX), Math.floor(b.y * FX), 4.0 * FX);
                hitSet.clear();
                let j = 0;
                while (j < got.length) {
                    const idx = got[j];
                    if (hitSet.has(idx) == false) {
                        hitSet.add(idx);
                        const en = enemyById.get(idx);
                        if (en != null && b.alive != 0) {
                            en.hp = en.hp - 1;
                            en.flash = 1.0;
                            b.alive = 0;
                            score = score + 25;
                            stats.set("hits", stats.get("hits") + 1);
                            liblila_dom_audio.setFrequency(bassNode, 110.0 + ((stats.get("hits") % 6) * 20.0));
                            spawnBurst(en.x, en.y, 7, idx + stats.get("hits"), 1.0, 0.85, 0.3);
                            if (en.hp <= 0) {
                                en.hp = 3;
                                en.x = (1 + ((idx * 3 + stats.get("wave")) % 14)) * TILE + 2.0;
                                en.y = 6.0;
                                en.path = [];
                                en.pi = 0;
                                en.replan = 0;
                                stats.set("wave", stats.get("wave") + 1);
                                spawnBurst(en.x, en.y, 10, idx + stats.get("wave"), 0.4, 0.9, 1.0);
                                score = score + 100;
                            }
                        }
                    }
                    j = j + 1;
                }
            }
        }
        i = i + 1;
    }
}

function updateParticles() {
    let i = 0;
    while (i < particles.length) {
        const p = particles[i];
        if (p.life > 0) {
            p.x = p.x + p.vx;
            p.y = p.y + p.vy;
            p.vy = p.vy + 0.08;
            p.vx = p.vx * 0.96;
            p.life = p.life - 1;
        }
        i = i + 1;
    }
}

function drawGame() {
    liblila_dom_canvas.clear(0.02, 0.02, 0.06, 1.0);
    liblila_dom_canvas.setFillGradient(bgGrad);
    liblila_dom_canvas.fillRect(0.0, 0.0, 64.0, 48.0);

    // arena pillars (cover tiles from the A* wall grid)
    liblila_dom_canvas.setFill(0.22, 0.28, 0.40, 1.0);
    let i = 0;
    while (i < walls.length) {
        if (walls[i] != 0) {
            const wx = (i % COLS) * TILE;
            const wy = Math.floor(i / COLS) * TILE;
            liblila_dom_canvas.fillRect(wx, wy, TILE, TILE);
        }
        i = i + 1;
    }
    liblila_dom_canvas.setFill(0.38, 0.48, 0.64, 1.0);
    liblila_dom_canvas.strokeRect(0.0, 0.0, 64.0, 48.0);

    // bullet streaks
    i = 0;
    while (i < bullets.length) {
        const b = bullets[i];
        if (b.alive != 0) {
            liblila_dom_canvas.setFill(1.0, 0.92, 0.35, 1.0);
            liblila_dom_canvas.arc(b.x, b.y, 1.6, 0.0, 6.28);
        }
        i = i + 1;
    }

    // enemies: rounded cores with a flash ring while hit
    i = 0;
    while (i < enemies.length) {
        const e = enemies[i];
        if (e.kind == 0) {
            liblila_dom_canvas.setFill(0.95 - e.flash * 0.4, 0.20, 0.25, 1.0);
        } else if (e.kind == 1) {
            liblila_dom_canvas.setFill(0.95, 0.55 - e.flash * 0.3, 0.12, 1.0);
        } else {
            liblila_dom_canvas.setFill(0.75, 0.25, 0.90, 1.0);
        }
        liblila_dom_canvas.roundRect(e.x - 2.4, e.y - 2.4, 4.8, 4.8, 1.4);
        liblila_dom_canvas.setFill(1.0, 1.0, 1.0, 0.5 + e.flash * 0.4);
        liblila_dom_canvas.fillRect(e.x - 1.0, e.y - 1.0, 2.0, 2.0);
        i = i + 1;
    }

    // player ship: engine glow, hull, cockpit
    liblila_dom_canvas.setFill(0.15, 0.85, 0.95, 0.85);
    liblila_dom_canvas.arc(playerX, PLAYER_Y + 2.0, 3.4, 0.0, 6.28);
    liblila_dom_canvas.setFill(0.20, 0.65, 0.95, 1.0);
    liblila_dom_canvas.fillRect(playerX - 3.6, PLAYER_Y - 2.8, 7.2, 5.0);
    liblila_dom_canvas.setFill(0.85, 0.98, 1.0, 1.0);
    liblila_dom_canvas.fillRect(playerX - 1.2, PLAYER_Y - 3.8, 2.4, 2.2);

    // pooled particles
    i = 0;
    while (i < particles.length) {
        const p = particles[i];
        if (p.life > 0) {
            const a = p.life / p.max;
            liblila_dom_canvas.setFill(p.r, p.g, p.b, 0.35 + a * 0.65);
            liblila_dom_canvas.fillRect(p.x - 0.8, p.y - 0.8, 1.6, 1.6);
        }
        i = i + 1;
    }

    // HUD: score pips + fixed text
    liblila_dom_canvas.setFill(1.0, 1.0, 1.0, 1.0);
    liblila_dom_canvas.fillText("GO", 2.0, 2.0);
    const pips = Math.floor(score / 25.0) % 12;
    liblila_dom_canvas.setFill(0.95, 0.85, 0.25, 1.0);
    let pi = 0;
    while (pi < pips) {
        liblila_dom_canvas.fillRect(26.0 + pi * 3.0, 3.0, 2.0, 5.0);
        pi = pi + 1;
    }
    const hp = 3 - (stats.get("leaks") % 4);
    liblila_dom_canvas.setFill(0.95, 0.25, 0.30, 1.0);
    liblila_dom_canvas.fillRect(2.0, 44.0, 4.0 + hp * 4.0, 2.0);
}

function step(ts) {
    if (audioReady == 0) {
        audioReady = 1;
        initAudio();
        setupWorld();
    }
    frameCount = frameCount + 1;
    liblila_dom_input.beginFrame();
    updatePlayer();
    updateEnemies();
    updateBullets();
    updateParticles();
    liblila_dom_audio.setGain(gainNode, 0.26 + (frameCount % 16) * 0.01);
    liblila_dom_audio.render();
    drawGame();
    liblila_dom_canvas.present();
    requestAnimationFrame(step);
}

requestAnimationFrame(step);
