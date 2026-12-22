local leaf = {}
leaf.v = 9
local b = {}
setmetatable(b, {__index = leaf})
local c = {}
setmetatable(c, {__index = b})
local d = {}
setmetatable(d, {__index = c})
print(d.v)
print(rawget(d, "v"))
print(rawget(c, "v"))
done = 9
