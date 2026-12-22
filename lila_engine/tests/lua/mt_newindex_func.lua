function assign(t, k, v)
  rawset(t, k, v + 1)
end
local mt = {__newindex = assign}
local t = {}
setmetatable(t, mt)
t[4] = 10
t[9] = 20
print(rawget(t, 4))
print(rawget(t, 9))
print(rawget(t, 5))
done = 32
