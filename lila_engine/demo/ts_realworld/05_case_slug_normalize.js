// expect: turbo-rush-game|TURBO-RUSH-GAME
function slug(text) {
  return text.trim().toLowerCase().split(" ").join("-");
}
const title = "  Turbo Rush Game  ";
localStorage.setItem("probe_out", slug(title) + "|" + slug(title).toUpperCase());
