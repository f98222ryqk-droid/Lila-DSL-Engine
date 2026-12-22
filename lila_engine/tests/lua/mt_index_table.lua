local base = {}
base.x = 10
base.y = 20
local t = {}
local mt = {__index = base}
setmetatable(t, mt)
print(t.x)
print(t.y)
print(t.x + t.y)
print(rawget(t, "x"))
done = 30
