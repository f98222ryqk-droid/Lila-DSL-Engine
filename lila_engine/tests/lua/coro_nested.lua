function child(x)
  local got = coroutine.yield(x + 1)
  return got + 2
end
function parent()
  local c = coroutine.create(child)
  local ok, v = coroutine.resume(c, 10)
  print(ok)
  print(v)
  local ok2, v2 = coroutine.resume(c, 20)
  print(ok2)
  print(v2)
  return v2
end
local p = coroutine.create(parent)
local ok, v = coroutine.resume(p)
print(ok)
print(v)
print(coroutine.status(p))
