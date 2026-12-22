local store = {}
local t = {}
local mt = {__newindex = store}
setmetatable(t, mt)
t.x = 5
t[3] = 7
print(rawget(t, "x"))
print(store.x)
print(rawget(t, 3))
print(store[3])
done = 12
