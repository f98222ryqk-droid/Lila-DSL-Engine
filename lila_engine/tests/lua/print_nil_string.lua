local t = {}
t[1] = "hello"
print(nil)
print("world")
print(t[1])
print(nil, "x", 3, true)
t[1] = nil
print(t[1])
ok = 0
if type(t[1]) == "nil" then ok = ok + 5 end
