local mt = {}
mt.__index = 5
local t = {}
setmetatable(t, mt)
local q = t.missing
