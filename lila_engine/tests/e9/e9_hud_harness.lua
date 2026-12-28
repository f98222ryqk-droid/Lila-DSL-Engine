-- E9 stock Lua 5.4 harness: loads the unmodified game and runs N updates.
local game = assert(loadfile(arg[1]))
game()
if init then init() end
local n = tonumber(arg[2]) or 1
for i = 1, n do
  update()
end
