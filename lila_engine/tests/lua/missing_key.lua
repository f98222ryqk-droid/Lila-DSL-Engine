local t = {}
t[1] = 5
print(t[9])
print(type(t[9]))
print(t.missing)
print(type(t.missing))
ok = 0
if type(t[9]) == "nil" then ok = ok + 1 end
if type(t.missing) == "nil" then ok = ok + 2 end
