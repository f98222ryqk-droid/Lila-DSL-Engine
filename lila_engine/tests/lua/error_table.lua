function f()
  local t = {}
  t.code = 7
  error(t)
end
local ok, e = pcall(f)
print(ok)
print(type(e))
print(e.code)
done = 1
