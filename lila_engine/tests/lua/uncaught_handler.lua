function bad()
  error("first")
end
function handler(e)
  error("handler-raised", 2)
end
local ok, r = xpcall(bad, handler)
print(ok)
