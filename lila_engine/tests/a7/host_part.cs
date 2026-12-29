public static class Mix
{
    public static fixed CsMix(fixed x, fixed y)
    {
        return x * 2.0 + y;
    }

    public static fixed CsViaLila(fixed x)
    {
        return LilaCallback(x) + 1.0;
    }
}
