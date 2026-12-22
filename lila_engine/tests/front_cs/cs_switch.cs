[LilaGame(Title = "CS SWITCH", Width = 96, Height = 64, Wrap = false)]
public struct Orb
{
    public fixed x;
    public u8 mode = 0;
}

public static class G
{
    public static u16 t = 0;
    public static u16 acc = 0;
}

public static class S
{
    public static void Init()
    {
        Lila.Spawn(new Orb { x = 1.0 });
    }

    public static void Update()
    {
        t = t + 1;
        switch (t % 4)
        {
            case 0:
                acc = acc + 1;
                break;
            case 1:
                acc = acc + 2;
                break;
            case 2:
                acc = acc + 3;
                break;
            default:
                acc = acc + 5;
                break;
        }
    }

    public static void Update(ref Orb e)
    {
        e.x += 2.0;
        switch (t % 3)
        {
            case 0:
                e.mode = 1;
                break;
            case 1:
                e.mode = 2;
                break;
            default:
                e.mode = 3;
                break;
        }
    }

    public static void Draw(in Orb e)
    {
        Lila.Drawq("orbs", e.x, 0.0, 0.0, 1.0, e.mode, 0xFF);
    }

    public static void Draw()
    {
        Lila.Num(acc, 1, 1, 0xFF);
    }
}
