function w()
  return 1
end
local c = coroutine.create(w)
local ok, v = coroutine.resume(c)
print(ok)
print(v)
print(coroutine.status(c))
local ok2, err = pcall(function() return coroutine.resume(c) end)
print(ok2)
print(err)
print(coroutine.status(c))
