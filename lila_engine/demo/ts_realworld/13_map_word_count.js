// expect: 3|3|true
function countWords(text) {
  const freq = new Map();
  for (const w of text.trim().toLowerCase().split(" ")) {
    const old = freq.get(w);
    freq.set(w, old === undefined ? 1 : Number(old) + 1);
  }
  return freq;
}
const freq = countWords("red blue red green blue red");
localStorage.setItem("probe_out",
  String(freq.get("red")) + "|" + String(freq.size) + "|" + String(freq.has("green")));
