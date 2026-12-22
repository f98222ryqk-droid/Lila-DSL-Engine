[LilaGame(Title = "CS SPAWN", Width = 96, Height = 64, Wrap = false)]
public struct Orb
{
    public fixed x;
    public fixed hp = 5;
}

public struct Spark
{
    public fixed px;
    public u8 ttl = 3;
}

public static class G
{
    public static u16 n = 0;
}

public static class S
{
    public static void Init()
    {
        Lila.Spawn(new Orb { x = 1.0 });
        Lila.Spawn(new Orb { x = 5.0 });
        Lila.Spawn(new Spark { px = 2.0 });
    }

    public static void Update()
    {
        n = n + 1;
        foreach (var o in Lila.All<Orb>())
        {
            Lila.Kill(o);
        }
        if (n % 5 == 0)
        {
            Lila.Spawn(new Orb { x = n });
        }
    }

    public static void Update(ref Spark e)
    {
        e.px = e.px + 1.0;
        e.ttl = e.ttl - 1;
        if (e.ttl == 0)
        {
            Lila.Kill(e);
        }
    }

    public static void Draw(in Orb e)
    {
        Lila.Drawq("orbs", e.x, 0.0, 0.0, 0.5, 0, 0xFF);
    }

    public static void Draw(in Spark e)
    {
        Lila.Drawq("sparks", e.px, 0.0, 0.0, 0.5, 0, 0xFF);
    }

    public static void Draw()
    {
        Lila.Num(n, 1, 1, 0xFF);
    }
}
