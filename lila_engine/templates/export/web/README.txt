{{TITLE}}
Build: {{BUILD_ID}}
Cart: {{CART_NAME}} (source sha256 {{CART_SHA256}})
Target: web

Files in this bundle:
  index.html    clean standalone page (canvas, keyboard, pointer, touch)
  game.wasm     LILA engine (same pinned Wasm; feature knobs preserved)
  loader.js     standalone loader; embeds the compiled cart and runs the page
  manifest.json deterministic build metadata
  README.txt    this file

Serve this directory over HTTP and open index.html. Opening it as a file://
URL may be blocked by the browser's fetch rule for game.wasm.
