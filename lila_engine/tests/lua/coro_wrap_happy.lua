function w(x)
  print(x)
  local got = coroutine.yield(4)
  return got + 1
end
local g = coroutine.wrap(w)
local a = g(5)
print(a)
local b = g(10)
print(b)
