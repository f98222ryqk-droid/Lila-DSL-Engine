function okf()
  local a, b = assert(true, "good")
  print(a)
  print(b)
  return 11
end
local ok, v = pcall(okf)
print(ok)
print(v)
function badf()
  assert(false, "bad")
  return 99
end
local ok2, e = pcall(badf)
print(ok2)
print(type(e))
print(e)
done = 1
