function w()
  local x = 1 + coroutine.yield(2)
  return x
end
local c = coroutine.create(w)
local ok, v = coroutine.resume(c)
print(ok)
print(v)
