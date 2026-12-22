local leaf = {}
leaf.v = 1
local prev = leaf
local i = 1
while i <= 9 do
  local nxt = {}
  local mt = {__index = prev}
  setmetatable(nxt, mt)
  prev = nxt
  i = i + 1
end
local q = prev.v
