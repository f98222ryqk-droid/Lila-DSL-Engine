-- E9 real tiny game fixture: Star Catcher (runs unmodified on Lua 5.4 and
-- through the LILA Lua frontend).
function init()
  px = 16
  py = 32
  vx = 24
  vy = 18
  star_x = 72
  star_y = 40
  score = 0
  lives = 3
end

function update()
  px = (px + vx) * 0.05
  py = py + vy * 0.05
  if px > 88 then
    px = 88
    vx = 0 - vx
  end
  if px < 8 then
    px = 8
    vx = 0 - vx
  end
  if py > 56 then
    py = 56
    vy = 0 - vy
  end
  if py < 8 then
    py = 8
    vy = 0 - vy
  end
  star_x = star_x + 0.5
  if star_x > 88 then
    star_x = 8
  end
  if (px - star_x) * (px - star_x) + (py - star_y) * (py - star_y) < 36 then
    score = score + 1
    star_y = 8 + (score - (score / 8) * 8) * 6
  end
  print("E9HUD", "PX", math.floor(px * 1000 + 0.5), math.floor(py * 1000 + 0.5), math.floor(vx * 1000 + 0.5), math.floor(vy * 1000 + 0.5), math.floor(star_x * 1000 + 0.5), math.floor(star_y * 1000 + 0.5))
  print("E9HUD", "ST", math.floor(score * 1000 + 0.5), math.floor(lives * 1000 + 0.5))

end
