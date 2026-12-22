local t = {}
local mt = {__index = {v = 6}}
local r = setmetatable(t, mt)
print(r == t)
print(type(r))
print(r.v)
print(getmetatable(r) == mt)
done = 6
