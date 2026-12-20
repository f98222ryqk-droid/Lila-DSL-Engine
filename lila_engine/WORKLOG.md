# Slice 12a reset under the 3-strike rule

Gate: `scripts/test_lights_shadow.sh` (lights half).
Failing assertion: `FAIL: sabotage runner build failed`, after `PASS: SABOTAGE lights landed`.
Expected: the sabotaged temporary runner builds and then fails the lit probe check.
Real: the Zig build of the sabotaged runner failed, so the anti-vacuous leg could not run.

Root cause: the sabotage patch replaced `lit_q = lightSum(hp, best.n);` with `lit_q = 0; // SABOTAGE lights` inside a block that still declared `const hp = ...;`. In Zig an unused local constant is a compile error, so the temporary runner did not compile. The light law and the lit probe values were correct (sphere `(255,53,53)`, box `(47,205,62)`, mesh `(52,105,255)`, terrain `(210,195,60)`); the sabotage patch was wrong because it left `hp` unused.

Slice 12a is reset. The next attempt will be split into smaller slices.
