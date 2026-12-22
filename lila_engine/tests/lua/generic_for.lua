local t = {3, 4, 5}
local s = 0
for k, v in ipairs(t) do
  s = s + k * v
end
print(s)
local u = {2, 6}
local p = 0
for k, v in pairs(u) do
  p = p + v
end
print(p)
