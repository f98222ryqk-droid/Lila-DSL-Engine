local store = {}
local mt = {__index = {z = 8}, __newindex = store}
local t = {}
setmetatable(t, mt)
print(t.z)
rawset(t, "z", 4)
print(rawget(t, "z"))
print(t.z)
rawset(t, "z", nil)
print(rawget(t, "z"))
print(t.z)
print(rawset(t, "q", 2) == t)
print(rawget(t, "q"))
done = 6
