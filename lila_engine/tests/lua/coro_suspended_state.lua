function w()
  local x = 10
  coroutine.yield(x)
  print(x + 1)
end
local c = coroutine.create(w)
local ok, v = coroutine.resume(c)
print(ok)
print(v)
print(coroutine.status(c))
