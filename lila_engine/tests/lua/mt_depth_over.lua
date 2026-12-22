local leaf = {}
leaf.v = 1
local prev = leaf
local i = 1
while i <= 8 do
  local nxt = {}
  local mt = {__index = prev}
  setmetatable(nxt, mt)
  prev = nxt
  i = i + 1
end
print(prev.v)
local top = {}
local mt2 = {__index = prev}
setmetatable(top, mt2)
prev = top
function probe(t)
  local q = t.v9
end
local ok, e = pcall(probe, prev)
print(ok)
print(type(e))
done = 1
