local empty = ""
print(#(empty .. empty))
local de = string.rep("", 5)
print(#de)
print("[" .. de .. "]!")
local n = 42
print("n=" .. n)
print(tostring(42))
print(tostring(3.5))
print(string.format("%s:%d:%%", "v", 7))
print(string.format("%s=%s", "flag", true))
print(string.rep("ab", 0))
print(#string.rep("ab", 0))
local z0 = 0
print(string.rep("ab", z0))
print(#string.rep("ab", z0))
print(string.rep("xy", 5))
local cnt = 3
print(string.rep("z", cnt))
local bigc = 20
local big = string.rep("ab", bigc)
print(#big)
print(big)
print(string.sub("abcdef", 2, 4))
print(string.sub("abcdef", -3, -1))
print(string.sub("abcdef", -99, 2))
print(string.sub("abcdef", 5, 99))
print(string.sub("abcdef", 4, 2))
print(string.sub("abcdef", 0, 0))
print(string.byte("A"))
print(string.char(65))
local rt = string.char(string.byte("Z") - 1)
print(rt)
local z = string.char(65, 0, 66)
print(#z)
print(string.byte(z, 1))
print(string.byte(z, 2))
print(string.byte(z, 3))
local lit = "a\0b"
print(#lit)
print(string.byte(lit, 2))
local zc = "a" .. string.char(0) .. "b"
print(#zc)
local t = {}
local k1 = string.format("%s%s", "k", "1")
local k2 = string.rep("k", 1) .. "1"
t[k1] = 10
print(t[k2])
print(t["k" .. "1"])
t[k2] = t[k2] + 5
print(t[k1])
local nk = "n" .. 7
t[nk] = "dyn" .. "val"
print(t["n7"])
local stored = "pre" .. string.format("%d", 9)
t.key = stored
print(t.key)
print(#t.key)
local s = "Ab" .. "c1"
print(#s)
print(string.len(s))
print(string.upper(s))
print(string.lower(s))
print(string.reverse(s))
local acc = ""
for i = 1, 3 do
  acc = acc .. i
end
print(acc)
local f = string.format("[%s]", s)
print(f)
