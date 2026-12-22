function leaf(n)
  if n == 0 then
    error("deep")
  end
  return n
end
function inner(n)
  local ok, v = pcall(leaf, n)
  if ok then
    return n
  end
  error("inner")
end
local ok1, e1 = pcall(inner, 0)
print(ok1)
print(e1)
local ok2, v2 = pcall(inner, 7)
print(ok2)
print(v2)
done = 1
