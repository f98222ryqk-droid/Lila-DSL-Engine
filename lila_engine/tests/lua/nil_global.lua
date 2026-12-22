g = nil
print(g)
print(type(g))
ok = 0
if type(g) == "nil" then ok = 1 end
g = 5
print(g)
print(type(g))
if type(g) == "number" then ok = ok + 10 end
