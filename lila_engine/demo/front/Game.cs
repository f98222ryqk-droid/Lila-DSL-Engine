// demo/front/Game.cs — the LILA C# frontend's proof cart (docs/FRONTENDS.md)
//
// The same game as demo/front/game.ts, authored in native C#: attributes
// carry the world/lighting/style config, structs carry the state, a static
// class carries the systems. `lilac build Game.cs` runs the adapter ->
// LilaFrontIr -> the 4 mapping laws -> the lower bridge -> the exact
// pipeline a .lila cart takes.
//
// Try it:
//   lilac front demo/front/Game.cs --emit-lila
//   lilac build demo/front/Game.cs        # -> Game.libyte
//
// The production adapter swaps the hand-written subset parser for Roslyn;
// the mapping LAWS and the LilaFrontIr emission are identical either way.

using System;

[assembly: LilaGame(Title = "CS WORLD FIELD", Width = 96, Height = 64, Wrap = false)]

[LilaWorld(Space = "iso_2_5d", Camera = "fixed_angle", Angle = 35, Bounds = "128 96 24")]
[LilaLayer(Name = "terrain", Kind = "static_grid", Max = 2048)]
[LilaLayer(Name = "actors", Kind = "dynamic_sprites", Max = 64)]
[LilaLayer(Name = "vfx", Kind = "analytic_fields", Max = 32)]
[LilaLighting(Sun = "-4 -8 -3 soft_penumbra", Lamps = 4)]
[LilaStyle(Name = "w3", Cel = "0.30 0.62 0.85", Sun = "1 2 1", Fog = "0x8090A8 4.0 16.0", Quantize = 24)]
[LilaRender(Prims = "sphere orbs 64; capsule beams 16; box walls 16; glow sparks 32;", Style = "w3", MaxPrims = 224, Tile = 32)]
[LilaText(Name = "hud", Value = "WORLD")]

// ---- the state (LAW 1: structs of scalar fields -> entities) ----
public struct Orb
{
    public fixed x;
    public fixed y;
    public fixed z;
    public fixed r;
    public u8 life = 90;
}

public struct Beam
{
    public fixed x;
    public fixed y;
    public fixed z;
    public fixed phase = 0.0;
}

public struct Wall
{
    public fixed x;
    public fixed y;
    public fixed z;
}

public struct Spark
{
    public fixed px;
    public u8 ttl = 30;
}

// a pool: dynamic rows with an exact capacity (LAW 3)
[LilaPool(Capacity = 256)]
public struct Trail
{
    public fixed px;
    public fixed py;
    public u8 ttl = 30;
}

public static class Globals
{
    public static u16 t = 0;
    public static u16 hits = 0;
    public static fixed aim = 48.0;
}

// ---- the systems (LAW 4: Init/Update/Draw by signature shape) ----
public static class Systems
{
    public static void Init()
    {
        Lila.Spawn(new Wall { x = 42.0, y = 26.0, z = 2.0 });
        Lila.Spawn(new Wall { x = 54.0, y = 26.0, z = 2.0 });
        Lila.Spawn(new Wall { x = 42.0, y = 38.0, z = 2.0 });
        Lila.Spawn(new Wall { x = 54.0, y = 38.0, z = 2.0 });

        for (u8 i = 0; i < 4; i++)
        {
            Lila.Spawn(new Beam { x = 43.5 + i * 3.0, y = 32.0, z = 4.0, phase = i * 0.8 });
            Lila.Push(new Trail { px = 40.0 + i * 1.5, py = 32.0, ttl = 30 });
        }
    }

    public static void Update()
    {
        t = t + 1;
        if (Lila.Key("fire"))
        {
            if (t % 12 == 0)
            {
                Lila.Spawn(new Orb { x = aim, y = 4.0, z = 10.0, r = 1.25 });
                hits = hits + 1;
            }
        }
        if (Lila.Key("left"))  { aim = aim - 1.0; }
        if (Lila.Key("right")) { aim = aim + 1.0; }
    }

    // deterministic math maps onto the LUT intrinsics (LAW 2)
    public static fixed AimWobble()
    {
        return Math.Abs(aim - 48.0);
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
        Lila.Drawq("orbs", e.x, e.y, e.z, e.r, 0, 0x8844CCFF);
    }

    public static void Draw(in Beam e)
    {
        Lila.Drawq("beams", e.x, e.y + e.phase, e.z, 0.75, 2.5, 0x66CCFFFF);
    }

    public static void Draw(in Wall e)
    {
        Lila.Drawq("walls", e.x, e.y, e.z, 0.5, 0, 0xB0B0B0FF);
    }

    public static void Draw()
    {
        Lila.Drawq("sparks", 48.0, 32.0, 6.0, 1.5, 0, 0x80FFAA44);
        Lila.Text("hud", 2, 2, 0x88AAFF);
        Lila.Num(hits, 2, 10, 0xFFFFFF);
    }
}
