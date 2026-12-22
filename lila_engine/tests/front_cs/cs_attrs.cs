[LilaGame(Title = "CS ATTR", Width = 96, Height = 64, Wrap = false)]
[LilaWorld(Space = "iso_2_5d", Camera = "fixed_angle", Angle = 35, Bounds = "128 96 24")]
[LilaLayer(Name = "terrain", Kind = "static_grid", Max = 2048)]
[LilaLayer(Name = "actors", Kind = "dynamic_sprites", Max = 64)]
[LilaLighting(Sun = "-4 -8 -3 soft_penumbra", Lamps = 4)]
[LilaStyle(Name = "w3", Cel = "0.30 0.62 0.85", Sun = "1 2 1", Fog = "0x8090A8 4.0 16.0", Quantize = 24)]
[LilaRender(Prims = "sphere orbs 64;", Style = "w3", MaxPrims = 224, Tile = 32)]
[LilaText(Name = "hud", Value = "CS ATTR")]
[LilaAnim(Name = "bob", Keys = "0 0; 32 20; 64 0")]
public struct Orb
{
    public fixed x;
    public fixed y;
    public fixed z;
    public u8 life = 20;
}

public static class G
{
    public static u16 t = 0;
    public static u16 hits = 0;
}

public static class S
{
    public static void Init()
    {
        Lila.Spawn(new Orb { x = 48.0, y = 32.0, z = 4.0 });
    }

    public static void Update()
    {
        t = t + 1;
        if (Lila.Key("fire"))
        {
            hits = hits + 1;
            if (t % 6 == 0)
            {
                Lila.Spawn(new Orb { x = 10.0, y = 20.0, z = 2.0 });
            }
        }
    }

    public static void Update(ref Orb e)
    {
        e.life = e.life - 1;
        if (e.life == 0)
        {
            Lila.Kill(e);
        }
    }

    public static void Draw(in Orb e)
    {
        Lila.Drawq("orbs", e.x, e.y, e.z, 1.0, Lila.Anim("bob", t), 0x8844CCFF);
    }

    public static void Draw()
    {
        Lila.Text("hud", 2, 2, 0x88AAFF);
        Lila.Num(hits + Lila.Rand(), 2, 10, 0xFFFFFF);
    }
}
