local n = 956
local full = string.rep("a", n)
print(#full)
local one = 1
local function boom()
  local x = string.rep("b", one)
end
local ok = pcall(boom)
print(ok)
print(#full)
print(string.byte(full, 1))
