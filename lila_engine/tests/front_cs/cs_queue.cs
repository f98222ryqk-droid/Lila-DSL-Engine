[LilaGame(Title = "CS QUEUE", Width = 96, Height = 64, Wrap = false)]
public static class G
{
    public static RingQueue<u8, 64> Q;
    public static LilaStack<u8, 64> S;
    public static u16 t = 0;
    public static u16 acc = 0;
}

public static class Sys
{
    public static void Update()
    {
        t = t + 1;
        Lila.QPush(Q, 1);
        Lila.QPush(Q, 2);
        Lila.SPush(S, 3);
        Lila.SPush(S, 4);
        acc = acc + Lila.QPop(Q) + Lila.SPop(S);
        if (t % 4 == 0)
        {
            Lila.QPush(Q, 7);
            Lila.SPush(S, 9);
        }
    }

    public static void Draw()
    {
        Lila.Num(acc + Lila.QLen(Q) + Lila.SLen(S), 1, 1, 0xFF);
    }
}
