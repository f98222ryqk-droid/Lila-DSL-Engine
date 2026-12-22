function w()
  error("kaput")
end
local g = coroutine.wrap(w)
g()
