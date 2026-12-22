ca = 0
cb = 0
function b()
  print(coroutine.status(ca))
  print(coroutine.status(cb))
  coroutine.yield(1)
  return 2
end
function a()
  local ok, v = coroutine.resume(cb)
  print(ok)
  print(v)
  coroutine.yield(3)
end
local x = coroutine.create(a)
ca = x
local y = coroutine.create(b)
cb = y
print(coroutine.status(x))
print(coroutine.status(y))
local ok1, v1 = coroutine.resume(x)
print(ok1)
print(v1)
print(coroutine.status(x))
local ok2, v2 = coroutine.resume(x)
print(ok2)
print(v2)
print(coroutine.status(x))
