local base = 10
local add = function(x)
  return base + x
end
local mul = function(x)
  return base * x
end
print(add(5))
print(mul(5))
print(add(mul(2)))
