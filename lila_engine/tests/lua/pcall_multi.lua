function pair(n)
  return n, n + 1, n * 2
end
local ok, a, b, c = pcall(pair, 5)
print(ok)
print(a)
print(b)
print(c)
done = 1
