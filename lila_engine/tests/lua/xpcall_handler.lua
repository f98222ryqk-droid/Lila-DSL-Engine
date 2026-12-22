function bad()
  error("oops")
end
function handler(e)
  print(type(e))
  print(e)
  return 77
end
local ok, r = xpcall(bad, handler)
print(ok)
print(r)
done = 1
