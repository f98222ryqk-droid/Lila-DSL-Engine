// gen_pass_analytic.wgsl — opt::render v2 synthesis (v83), rule-derived kernel
// AUTO-GENERATED from /workspace/chats/09f994363958fd194c3a4579/lila_engine/build/render_gate/world_struct.lila's ::world/::entities/::lighting blocks — DO NOT EDIT.
// Structural hash f6f74f9ff2ab6b1b: gameplay/level edits reuse this artifact (the <50 ms loop).
// D1: the tiled analytic solver — the v78 module (this plan REUSES it:
// one generated solver, any mixture of sphere/glow/capsule/box). The
// kernel itself is generated_renderer.wgsl (naga-validated by the v1
// path); this stub pins the plan's plane and tile contract so the graph
// is complete and inspectable.
const MOSAIC_PLANE: u32 = 224u;
const MOSAIC_TILE: u32 = 32u;
// see: generated_renderer.wgsl (the shipped kernel; RG1 pins it
// byte-identical to the oracle, RG2 pins the bins' conservativeness)
