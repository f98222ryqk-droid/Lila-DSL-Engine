# NavMesh

- **Slice 8a bake:** `.lilascene` geometry bakes to `.linav` (format `LINV` v1) with sorted walkable grid cells, height, slope flag and N/E/S/W links; errors are named `E_NAV_*`.
- **Slice 8b path:** `nav_file "..."` loads a `.linav` at compile time; runtime A* uses 4-way links, lower-row then lower-column tie-break, a 256-node budget, line-of-sight smoothing and fixed-step seek/arrive; agent state lives in hashed SimArena `c.mem`.
- **Slice 8c avoidance:** `nav_avoid_step()` (and the automatic fixed step) runs RVO-style local avoidance with a 64-agent cap, 4 fixed iterations in agent-index order, look-ahead range 2.0, avoidance radius 0.7, horizon 1.2 and hard separation 0.5, at speed 4.0; the two-agent corridor gate keeps a minimum centre gap of 0.62 units and never leaves a walkable cell.
