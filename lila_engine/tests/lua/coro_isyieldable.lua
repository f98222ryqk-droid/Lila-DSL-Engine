function yes()
  print(coroutine.isyieldable())
  coroutine.yield(1)
  return 2
end
local c = coroutine.create(yes)
print(coroutine.isyieldable())
local ok, v = coroutine.resume(c)
print(ok)
print(v)
local ok2, v2 = coroutine.resume(c)
print(ok2)
print(v2)
function no()
  print(coroutine.isyieldable())
  return 3
end
local d = coroutine.create(no)
local ok3, v3 = coroutine.resume(d)
print(ok3)
print(v3)
