local plain = {}
local m = getmetatable(plain)
print(type(m))
print(m == nil)
local mt = {}
local t = {}
setmetatable(t, mt)
local got = getmetatable(t)
print(type(got))
print(got == mt)
done = 8
