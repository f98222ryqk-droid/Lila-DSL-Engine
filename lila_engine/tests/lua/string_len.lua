local t = {}
t[1] = "hello"
t[2] = "world!!"
print(#t[1])
print(#t[2])
print(#"abc")
ok = 0
if #t[1] == 5 then ok = ok + 1 end
if #t[2] == 7 then ok = ok + 2 end
if #"abcd" == 4 then ok = ok + 4 end
