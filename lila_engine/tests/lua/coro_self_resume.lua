co = 0
function selfbody()
  local ok, err = coroutine.resume(co)
  print(ok)
  print(err)
end
local c = coroutine.create(selfbody)
co = c
local ok, err = pcall(function() return coroutine.resume(c) end)
print(ok)
print(err)
print(coroutine.status(c))
