function w(a, b)
  print(a)
  print(b)
  return 7, 8, 9
end
local c = coroutine.create(w)
print(coroutine.status(c))
local ok, x, y, z = coroutine.resume(c, 1, 2)
print(ok)
print(x)
print(y)
print(z)
print(coroutine.status(c))
