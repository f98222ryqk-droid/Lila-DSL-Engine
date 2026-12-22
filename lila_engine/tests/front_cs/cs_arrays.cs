[LilaGame(Title = "CS ARRAYS", Width = 96, Height = 64, Wrap = false)]
public static class G
{
    public static fixed[] xs = new fixed[] { 1.0, 2.0, 3.0 };
    public static u16 i = 0;
    public static fixed sum = 0.0;
}

public static class S
{
    public static void Update()
    {
        fixed[] a = new fixed[] { 0.5, 1.5, 2.5 };
        i = i + 1;
        xs[0] = xs[0] + 0.25;
        a[1] = a[0] + a[2];
        sum = sum + xs[0] + a[1];
    }

    public static void Draw()
    {
        Lila.Num(sum, 1, 1, 0xFF);
    }
}
