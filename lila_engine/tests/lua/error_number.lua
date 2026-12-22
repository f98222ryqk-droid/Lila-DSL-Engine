function f()
  error(42, 2)
end
local ok, e = pcall(f)
print(ok)
print(type(e))
print(e)
done = 1
