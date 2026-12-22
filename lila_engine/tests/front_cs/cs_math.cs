[LilaGame(Title = "CS MATH", Width = 96, Height = 64, Wrap = false)]
public static class G
{
    public static fixed a = 1.0;
    public static fixed v = 0.0;
    public static fixed x = 0.0;
}

public static class S
{
    public static void Update()
    {
        a = a + 1.0;
        x = Math.Sin(a) + Math.Cos(a) + Math.Abs(-1.5) + Math.Min(a, 4.0) + Math.Max(a, 0.5)
            + Math.Floor(a * 0.3) + Math.Ceiling(a * 0.2) + Math.Round(a * 0.4)
            + Math.Sqrt(16.0) + Math.Pow(a, 2) + Math.Hypot(3.0, 4.0);
        v = v + x;
    }

    public static void Draw()
    {
        Lila.Num(v, 1, 1, 0xFF);
    }
}
