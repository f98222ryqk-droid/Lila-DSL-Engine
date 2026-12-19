// expect: ada|pen|2|true
const cart = { customer: "ada", items: ["pen", "ink"], qty: 2 };
const json = JSON.stringify(cart);
const back = JSON.parse(json);
localStorage.setItem("probe_out",
  back.customer + "|" + back.items[0] + "|" + String(back.qty) + "|" + String(json.includes("ink")));
