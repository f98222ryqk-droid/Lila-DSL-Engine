[LilaGame(Title = "CS CLASS", Width = 96, Height = 64, Wrap = false)]
public class Player
{
    public fixed x = 0.0;
    public fixed y = 0.0;

    public Player(fixed sx)
    {
        this.x = sx;
    }

    public void Move(fixed dx, fixed dy)
    {
        this.x += dx;
        this.y += dy;
    }
}

public static class G
{
    public static Player p = new Player(4.0);
    public static u16 t = 0;
}

public static class S
{
    public static void Update()
    {
        t = t + 1;
        p.Move(1.0, 0.5);
    }

    public static void Draw()
    {
        Lila.Drawq("orbs", p.x, p.y, 0.0, 1.0, 0, 0xFF);
        Lila.Num(t, 1, 1, 0xFF);
    }
}
