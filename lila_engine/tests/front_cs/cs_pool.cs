[LilaGame(Title = "CS POOL", Width = 96, Height = 64, Wrap = false)]
[LilaPool(Capacity = 8)]
public struct Trail
{
    public fixed px;
    public fixed py;
    public u8 ttl = 4;
}

public static class G
{
    public static u16 t = 0;
    public static u16 removed = 0;
}

public static class S
{
    public static void Init()
    {
        for (u8 i = 0; i < 3; i++)
        {
            Lila.Push(new Trail { px = i * 1.5, py = 2.0 });
        }
    }

    public static void Update()
    {
        t = t + 1;
        if (t % 5 == 0)
        {
            Lila.Push(new Trail { px = t, py = 3.0 });
        }
        foreach (var e in Lila.All<Trail>())
        {
            e.px = e.px + 0.25;
            e.ttl = e.ttl - 1;
            if (e.ttl == 0)
            {
                Lila.Remove(e);
                removed = removed + 1;
            }
        }
    }

    public static void Draw()
    {
        foreach (var e in Lila.All<Trail>())
        {
            Lila.Drawq("trails", e.px, e.py, 0.0, 0.5, 0, 0xFF);
        }
        Lila.Num(removed, 1, 1, 0xFF);
    }
}
