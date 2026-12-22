function idx()
  local z = nil
  local q = z.x
end
local ok, e = pcall(idx)
print(ok)
print(type(e))
function set_then_err(g)
  g.v = 9
  local z = nil
  local q = z.x
end
local t = {}
local ok2, e2 = pcall(set_then_err, t)
print(ok2)
print(t.v)
function call_bad()
  local x = 1
  x()
end
local ok3, e3 = pcall(call_bad)
print(ok3)
print(type(e3))
done = 1
