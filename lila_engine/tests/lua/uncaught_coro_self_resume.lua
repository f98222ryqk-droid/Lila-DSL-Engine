co = 0
function selfbody()
  coroutine.resume(co)
end
local c = coroutine.create(selfbody)
co = c
local ok = coroutine.resume(c)
print(ok)
