[LilaGame(Title = "CS PLAIN", Width = 96, Height = 64, Wrap = false)]
public struct Orb
{
    public fixed x;
    public fixed y;
    public u8 life = 30;
}

public static class G
{
    public static u16 t = 0;
    public static fixed aim = 12.0;
}

public static class S
{
    public static void Init()
    {
        Lila.Spawn(new Orb { x = 10.0, y = 20.0 });
    }

    public static void Update()
    {
        t = t + 1;
        aim = aim + 0.25;
        if (t % 10 == 0)
        {
            Lila.Spawn(new Orb { x = aim, y = 5.0 });
        }
    }

    public static void Update(ref Orb e)
    {
        e.x = e.x + 1.0;
        e.life = e.life - 1;
        if (e.life == 0)
        {
            Lila.Kill(e);
        }
    }

    public static void Draw(in Orb e)
    {
        Lila.Drawq("orbs", e.x, e.y, 0.0, 1.0, 0, 0xFFFFFFFF);
    }

    public static void Draw()
    {
        Lila.Num(t, 2, 2, 0xFF);
    }
}
