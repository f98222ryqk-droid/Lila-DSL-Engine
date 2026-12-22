function w()
  coroutine.yield(1)
  error("kaput")
  return 0
end
local g = coroutine.wrap(w)
local a = g()
print(a)
local ok, err = pcall(g)
print(ok)
print(err)
