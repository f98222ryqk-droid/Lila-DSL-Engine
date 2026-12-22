function evil()
  coroutine.yield(1)
end
local ok, err = pcall(evil)
print(ok)
print(err)
print(coroutine.isyieldable())
