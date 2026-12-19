// expect: WIDGET|10|10
const raw = '{"name":" widget ","price":"2.5","qty":"4"}';
const order = JSON.parse(raw);
order.name = order.name.trim().toUpperCase();
order.total = Number(order.price) * Number(order.qty);
const back = JSON.parse(JSON.stringify(order));
localStorage.setItem("probe_out",
  back.name + "|" + String(order.total) + "|" + String(back.total));
