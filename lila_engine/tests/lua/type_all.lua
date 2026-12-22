local t = {}
function f() end
print(type(nil))
print(type(1))
print(type("s"))
print(type(t))
print(type(f))
print(type(true))
print(type(1) == "number")
print(type(nil) == "nil")
print(type(t) == "table")
print(type(f) == "function")
print(type(true) == "boolean")
print(type("s") == "string")
ok = 0
if type(t) == "table" then ok = ok + 1 end
if type(f) == "function" then ok = ok + 2 end
