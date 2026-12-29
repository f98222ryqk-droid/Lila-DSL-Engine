local s = string.rep("a", 10)
local huge = 5000
local function boom()
  local x = string.rep("b", huge)
end
local ok = pcall(boom)
print(ok)
print(s)
local after = string.rep("c", 5)
print(after)
