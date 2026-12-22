{{TITLE}}
Build: {{BUILD_ID}}
Cart: {{CART_NAME}} (source sha256 {{CART_SHA256}})
Target: linux

Files in this bundle:
  run.sh        launcher for the bundled native runner and cart
  lila-runner   native LILA runner (Linux x86-64)
  game.libyte   compiled cart
  manifest.json deterministic build metadata
  README.txt    this file

Run ./run.sh. Extra arguments go to the native runner (for example
--no-audio --frames 60 --state-hash-abi).
