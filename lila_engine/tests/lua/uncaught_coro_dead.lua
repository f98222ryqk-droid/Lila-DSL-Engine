function w()
  return 1
end
local c = coroutine.create(w)
local ok, v = coroutine.resume(c)
print(ok)
print(v)
local ok2, err2 = coroutine.resume(c)
print(ok2)
