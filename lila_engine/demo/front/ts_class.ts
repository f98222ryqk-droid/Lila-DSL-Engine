// demo/front/ts_class.ts — classes with fields, a constructor and methods.
//
// The frontend builds the one module-level instance AT COMPILE TIME: each
// field becomes a flat LILA global (`player_x`) and each method becomes a
// flat helper (`player_move`). Nothing is allocated at run time, and `this`
// never exists in the cartridge.
//
//   lilac front demo/front/ts_class.ts --emit-lila
//   lilac build demo/front/ts_class.ts

class Player {
    x: number = 48;
    y: number = 32;
    hp: number = 3;
    speed: number = 1.5;

    constructor(x: number, y: number) {
        this.x = x;
        this.y = y;
    }

    move(dx: number, dy: number) {
        this.x += dx * this.speed;
        this.y += dy * this.speed;
    }

    hurt(n: number) {
        this.hp -= n;
        if (this.hp <= 0) this.hp = 0;
    }
}

const player = new Player(48, 32);

function update() {
    player.move(1.0, 0.0);
    player.hurt(1);
}
