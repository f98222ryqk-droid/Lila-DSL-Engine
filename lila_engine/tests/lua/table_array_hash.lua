local t = {10, 20, 30, k = 7, m = 5}
t[4] = 40
t.x = 3
print(t[1] + t[2] + t[3] + t[4])
print(t["k"] + t.m + t.x)
print(#t)
t[1] = 11
print(t[1] + #t)
