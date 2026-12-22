function w()
  local sum = 0
  for i = 1, 3 do
    if i > 1 then
      local got = coroutine.yield(i * 10)
      sum = sum + got
    else
      coroutine.yield(i * 10)
    end
  end
  return sum
end
local c = coroutine.create(w)
local ok1, v1 = coroutine.resume(c)
print(ok1)
print(v1)
local ok2, v2 = coroutine.resume(c, 5)
print(ok2)
print(v2)
local ok3, v3 = coroutine.resume(c, 7)
print(ok3)
print(v3)
local ok4, v4 = coroutine.resume(c, 9)
print(ok4)
print(v4)
print(coroutine.status(c))
