function w()
  coroutine.yield(1)
  return 2
end
local c = coroutine.create(w)
local ok, v = coroutine.resume(c)
print(ok)
print(v)
print(coroutine.status(c))
print(coroutine.close(c))
print(coroutine.status(c))
print(coroutine.close(c))
print(coroutine.status(c))
