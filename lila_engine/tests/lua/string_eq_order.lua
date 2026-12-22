local t = {}
t.a = "alpha"
t.b = "beta"
t.c = "alpha"
print(t.a == t.c)
print(t.a == t.b)
print(t.a ~= t.b)
print(t.a < t.b)
print(t.b < t.a)
print(t.a <= t.c)
print(t.a > t.b)
print(t.a >= t.c)
ok = 0
if t.a == "alpha" then ok = ok + 1 end
if t.a < "beta" then ok = ok + 2 end
if t.b > "alpha" then ok = ok + 4 end
print(ok)
