function f()
  error("boom")
end
local ok, e = pcall(f)
print(ok)
print(type(e))
print(e)
done = 1
