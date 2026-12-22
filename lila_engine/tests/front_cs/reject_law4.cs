public struct Orb
{
    public fixed x;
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
    }

    public static void Draw(in Orb e)
    {
        e.x = 1.0;
    }
}
