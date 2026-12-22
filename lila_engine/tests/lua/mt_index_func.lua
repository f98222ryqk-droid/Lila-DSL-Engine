local mt = {}
mt.__index = function(t, k)
  return k + 7
end
local t = {}
setmetatable(t, mt)
print(t[5])
print(t[35])
print(rawget(t, 5))
print(type(rawget(t, 5)))
done = 47
