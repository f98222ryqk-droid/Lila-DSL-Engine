public static class Mix
{
    public static fixed Pick(fixed a, bool b)
    {
        if (b) { return a; }
        return 0.0;
    }
}
