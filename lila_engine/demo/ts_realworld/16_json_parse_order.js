// expect: 42:book:12.5
const data = JSON.parse('{"order":{"id":42,"items":["pen","book"]},"total":12.5}');
const label = String(data.order.id) + ":" + data.order.items[1] + ":" + String(data.total);
localStorage.setItem("probe_out", label);
