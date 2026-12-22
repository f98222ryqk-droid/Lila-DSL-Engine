[LilaGame(Title = "CS BYTE", Width = 96, Height = 64, Wrap = false)]
public static class G
{
    public static u16 t = 0;
    public static u16 aim = 48;
}

public static class S
{
    public static void Update()
    {
        t = t + 1;
        aim = aim + 1;
        if (aim > 60)
        {
            aim = 48;
        }
    }

    public static void Draw()
    {
        Lila.Num(aim, 1, 1, 0xFF);
    }
}
