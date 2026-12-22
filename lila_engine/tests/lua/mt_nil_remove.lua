local mt = {__index = {fallback = 8}}
local t = {fallback = 3, extra = 5}
setmetatable(t, mt)
print(t.fallback)
t.fallback = nil
print(rawget(t, "fallback"))
print(t.fallback)
print(t.extra)
done = 16
