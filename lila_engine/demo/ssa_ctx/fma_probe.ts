let x: number = 1.5;
let y: number = 2.25;
let acc: number = 0.0;
function update() {
  acc = x * 1.0 + y;
  acc = acc * 2.0 + 1.0;
  let a = 0.5;
  let b = 4.0;
  let c = 1.0;
  let k = a * b + c;
  acc = acc + k;
  x = x + 1.0;
  y = y * 0.5;
}
