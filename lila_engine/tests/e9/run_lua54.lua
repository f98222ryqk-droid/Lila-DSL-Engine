-- E9 unmodified Lua 5.4 harness: loads the game file as-is and samples state.
local game = assert(loadfile(arg[1]))
game()
init()
for t = 0, 120 do
  if t % 30 == 0 then
    print("E9", t, math.floor(px * 1000 + 0.5), math.floor(py * 1000 + 0.5), math.floor(vx * 1000 + 0.5), math.floor(vy * 1000 + 0.5), math.floor(star_x * 1000 + 0.5), math.floor(star_y * 1000 + 0.5), math.floor(score * 1000 + 0.5))
  end
  if t < 120 then
    update()
  end
end
