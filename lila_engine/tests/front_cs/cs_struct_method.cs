[LilaGame(Title = "CS STRUCT METHOD", Width = 96, Height = 64, Wrap = false)]
public struct Orb
{
    public fixed x;
    public fixed y = 0.0;

    public void Step(fixed dx)
    {
        this.x = this.x + dx;
    }
}

public static class G
{
    public static u16 t = 0;
}

public static class S
{
    public static void Init()
    {
        Lila.Spawn(new Orb { x = 2.0 });
    }

    public static void Update(ref Orb e)
    {
        e.Step(1.0);
        t = t + 1;
    }

    public static void Draw(in Orb e)
    {
        Lila.Drawq("orbs", e.x, e.y, 0.0, 1.0, 0, 0xFF);
    }

    public static void Draw()
    {
        Lila.Num(t, 1, 1, 0xFF);
    }
}
