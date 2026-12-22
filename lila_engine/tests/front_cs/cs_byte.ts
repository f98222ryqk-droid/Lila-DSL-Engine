Lila.game({ title: "CS BYTE", width: 96, height: 64, wrap: false });
Lila.global({ t: ["u16", 0], aim: ["u16", 48] });
function update() {
    t = t + 1;
    aim = aim + 1;
    if (aim > 60) { aim = 48; }
}
function draw() { Lila.num(aim, 1, 1, 0xFF); }
