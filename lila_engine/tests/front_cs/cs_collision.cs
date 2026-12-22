[LilaGame(Title = "CS COLLISION", Width = 96, Height = 64, Wrap = false)]
public struct Enemy
{
    public fixed x;
    public fixed y;
    public u8 hp = 5;
}

public struct Player
{
    public fixed x;
    public fixed y;
    public u8 hp = 9;
}

public static class G
{
    public static u16 t = 0;
}

public static class S
{
    public static void Init()
    {
        Lila.Spawn(new Enemy { x = 1.0, y = 2.0, hp = 5 });
        Lila.Spawn(new Player { x = 10.0, y = 20.0, hp = 9 });
    }

    public static void Update()
    {
        t = t + 1;
    }

    public static void Update(ref Enemy e)
    {
        e.x += 1.0;
        e.hp -= 1;
        if (e.hp == 0)
        {
            Lila.Kill(e);
        }
    }

    public static void Update(ref Player e)
    {
        e.x -= 0.5;
        e.hp -= 1;
        if (e.hp == 0)
        {
            Lila.Kill(e);
        }
    }

    public static void Draw(in Enemy e)
    {
        Lila.Drawq("enemies", e.x, e.y, 0.0, 0.5, 0, 0xFF);
    }

    public static void Draw(in Player e)
    {
        Lila.Drawq("players", e.x, e.y, 0.0, 0.5, 0, 0xFF);
    }

    public static void Draw()
    {
        Lila.Num(t, 1, 1, 0xFF);
    }
}
