local t = {10, 20, 30, k = 7}
t[3] = nil
t["k"] = nil
print(#t)
print(type(t[3]))
print(t[1] + t[2])
ok = 0
if type(t[3]) == "nil" then ok = 1 end
if t[2] == 20 then ok = ok + 2 end
if #t == 2 then ok = ok + 4 end
