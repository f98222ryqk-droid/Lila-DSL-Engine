// ===========================================================================
// AUTO-GENERATED from spec/render_spec.toml — DO NOT EDIT
// ===========================================================================
// The Table-Driven Synthesis Pipeline (compiler/build.rs) stamped this
// file from the feature manifest. Edit spec/render_spec.toml and rebuild
// (`cargo build`); never this file. Deterministic: the same spec bytes
// synthesize byte-identical output (scripts/render_gate.sh step 0).
//
// Every arm carries its spec line number (`// [spec/render_spec.toml:N]`)
// — a compile error here points at the spec entry in seconds (R2).
//
// The pipeline's 6 artifacts (R1 — all committed, no OUT_DIR):
//   compiler/src/gen_spec_registry.rs            the Rust registry (kinds/wire/limits)
//   compiler/src/gen_opcodes.rs                  the VM opcode vocabulary (consts/sig/mnemonics)
//   compiler/src/gen_spec_gates.rs               the Rust differential gates
//   runtime/src/gen_spec_registry.zig            the Zig registry + Kind/OP cross-pins
//   runtime/src/gen_gates.zig                    the Zig gate harness
//   runtime/src/gen_host_abi.zig                 the host ABI registry + export pins
//
// SPEC_HASH 0x99bcb084393ba0e5 — FNV-1a over the spec's canonical form; the SAME
// constant is stamped into every artifact and cross-pinned by the gates.
// SYNTHESIZED GATE HARNESS (R3): one test family per feature block —
// boundary probes derived from the spec's own numeric limits, driven
// through the REAL lexer+parser+codegen surfaces (never string compares
// against generated text alone). Compiled into the lib's test target
// (lib.rs: #[cfg(test)] mod gen_spec_gates).
#![cfg(test)]

use crate::gen_spec_registry::*;

// the probe driver: a full cart through the REAL frontend — the same
// flow main.rs uses (lex, parse, then drain every recorded error).
fn parse_cart(src: &str) -> Result<(), String> {
    let (toks, atom_names) = crate::lexer::Lexer::new(src).tokenize()?;
    let mut p = crate::parser::Parser::new(toks, atom_names);
    p.parse_program()?;
    crate::drain_parse_errors(&p)
}

fn style_cart(node_src: &str) -> String {
    format!(
        "game {{ title: \"T\"  width: 64  height: 64  wrap: false }}\nstyle #s {{ {} }}\nrender #r {{ prim sphere a (64); style: #s; }}\nfn update() {{}}\nfn draw() {{}}\n",
        node_src
    )
}

fn assert_ok(node_src: &str, why: &str) {
    if let Err(e) = parse_cart(&style_cart(node_src)) {
        panic!("spec probe '{}' should parse, but was refused: {}", why, e);
    }
}

fn assert_refused(node_src: &str, why: &str, marker: &str) {
    match parse_cart(&style_cart(node_src)) {
        Ok(()) => panic!("spec probe '{}' should be refused loudly, but the parser accepted it", why),
        Err(e) => assert!(
            e.contains(marker),
            "spec probe '{}' refused for the WRONG reason (wanted '{}', got: {})",
            why, marker, e
        ),
    }
}

// ---------------------------------------------------------------------------
// [[opcode]] gates — the spec pins the real code generators. v81: the
// constants are GENERATED (gen_opcodes.rs, glob-re-exported as
// codegen::OP_*), so these pins are the drift alarms between the
// manifest and every handwritten consumer that still owns an arm.
// ---------------------------------------------------------------------------
/// every spec opcode's code IS codegen's effective OP_* constant (the
/// glob re-export carries gen_opcodes.rs — a hand-shadowed local const
/// in codegen.rs beats the re-export and mismatches here, loudly)
#[test]
fn opcodes_pin_codegen_constants() {
    for spec in OPCODES {
        let actual = match spec.name {
            "MESH_TILE" => crate::codegen::OP_MESH_TILE, // [spec/render_spec.toml:75]
            "PUSH_S8" => crate::codegen::OP_PUSH_S8, // [spec/render_spec.toml:81]
            "PUSH_POOL" => crate::codegen::OP_PUSH_POOL, // [spec/render_spec.toml:87]
            "LD_LOCAL" => crate::codegen::OP_LD_LOCAL, // [spec/render_spec.toml:93]
            "ST_LOCAL" => crate::codegen::OP_ST_LOCAL, // [spec/render_spec.toml:100]
            "LD_GLBL" => crate::codegen::OP_LD_GLBL, // [spec/render_spec.toml:107]
            "ST_GLBL" => crate::codegen::OP_ST_GLBL, // [spec/render_spec.toml:114]
            "LD_ENT" => crate::codegen::OP_LD_ENT, // [spec/render_spec.toml:121]
            "ST_ENT" => crate::codegen::OP_ST_ENT, // [spec/render_spec.toml:128]
            "ADD_F" => crate::codegen::OP_ADD_F, // [spec/render_spec.toml:135]
            "SUB_F" => crate::codegen::OP_SUB_F, // [spec/render_spec.toml:141]
            "MUL_F" => crate::codegen::OP_MUL_F, // [spec/render_spec.toml:147]
            "DIV_F" => crate::codegen::OP_DIV_F, // [spec/render_spec.toml:153]
            "ADD_I" => crate::codegen::OP_ADD_I, // [spec/render_spec.toml:159]
            "SUB_I" => crate::codegen::OP_SUB_I, // [spec/render_spec.toml:165]
            "MUL_I" => crate::codegen::OP_MUL_I, // [spec/render_spec.toml:171]
            "DIV_I" => crate::codegen::OP_DIV_I, // [spec/render_spec.toml:177]
            "MOD_I" => crate::codegen::OP_MOD_I, // [spec/render_spec.toml:183]
            "AND_I" => crate::codegen::OP_AND_I, // [spec/render_spec.toml:189]
            "OR_I" => crate::codegen::OP_OR_I, // [spec/render_spec.toml:195]
            "XOR_I" => crate::codegen::OP_XOR_I, // [spec/render_spec.toml:201]
            "SHL" => crate::codegen::OP_SHL, // [spec/render_spec.toml:207]
            "SHR" => crate::codegen::OP_SHR, // [spec/render_spec.toml:213]
            "AND_B" => crate::codegen::OP_AND_B, // [spec/render_spec.toml:219]
            "OR_B" => crate::codegen::OP_OR_B, // [spec/render_spec.toml:225]
            "NOT_B" => crate::codegen::OP_NOT_B, // [spec/render_spec.toml:231]
            "NEG" => crate::codegen::OP_NEG, // [spec/render_spec.toml:237]
            "EQ_F" => crate::codegen::OP_EQ_F, // [spec/render_spec.toml:243]
            "NE_F" => crate::codegen::OP_NE_F, // [spec/render_spec.toml:249]
            "LT_F" => crate::codegen::OP_LT_F, // [spec/render_spec.toml:255]
            "GT_F" => crate::codegen::OP_GT_F, // [spec/render_spec.toml:261]
            "LE_F" => crate::codegen::OP_LE_F, // [spec/render_spec.toml:267]
            "GE_F" => crate::codegen::OP_GE_F, // [spec/render_spec.toml:273]
            "EQ_I" => crate::codegen::OP_EQ_I, // [spec/render_spec.toml:279]
            "NE_I" => crate::codegen::OP_NE_I, // [spec/render_spec.toml:285]
            "LT_I" => crate::codegen::OP_LT_I, // [spec/render_spec.toml:291]
            "GT_I" => crate::codegen::OP_GT_I, // [spec/render_spec.toml:297]
            "LE_I" => crate::codegen::OP_LE_I, // [spec/render_spec.toml:303]
            "GE_I" => crate::codegen::OP_GE_I, // [spec/render_spec.toml:309]
            "SIN" => crate::codegen::OP_SIN, // [spec/render_spec.toml:315]
            "COS" => crate::codegen::OP_COS, // [spec/render_spec.toml:321]
            "RAND_MAX" => crate::codegen::OP_RAND_MAX, // [spec/render_spec.toml:327]
            "ANIM" => crate::codegen::OP_ANIM, // [spec/render_spec.toml:333]
            "KEY" => crate::codegen::OP_KEY, // [spec/render_spec.toml:339]
            "JMP" => crate::codegen::OP_JMP, // [spec/render_spec.toml:345]
            "JZ" => crate::codegen::OP_JZ, // [spec/render_spec.toml:351]
            "JNZ" => crate::codegen::OP_JNZ, // [spec/render_spec.toml:357]
            "FOR_BGN" => crate::codegen::OP_FOR_BGN, // [spec/render_spec.toml:363]
            "FOR_ADV" => crate::codegen::OP_FOR_ADV, // [spec/render_spec.toml:369]
            "SPAWN" => crate::codegen::OP_SPAWN, // [spec/render_spec.toml:375]
            "KILL" => crate::codegen::OP_KILL, // [spec/render_spec.toml:381]
            "SFX" => crate::codegen::OP_SFX, // [spec/render_spec.toml:387]
            "MUSIC" => crate::codegen::OP_MUSIC, // [spec/render_spec.toml:393]
            "STOP_MUSIC" => crate::codegen::OP_STOP_MUSIC, // [spec/render_spec.toml:399]
            "GOTO" => crate::codegen::OP_GOTO, // [spec/render_spec.toml:405]
            "DRAW" => crate::codegen::OP_DRAW, // [spec/render_spec.toml:411]
            "DRAW_TEXT" => crate::codegen::OP_DRAW_TEXT, // [spec/render_spec.toml:417]
            "DRAW_NUM" => crate::codegen::OP_DRAW_NUM, // [spec/render_spec.toml:423]
            "CALL_TBL" => crate::codegen::OP_CALL_TBL, // [spec/render_spec.toml:429]
            "COUNT" => crate::codegen::OP_COUNT, // [spec/render_spec.toml:435]
            "RET" => crate::codegen::OP_RET, // [spec/render_spec.toml:441]
            "CALL_FN" => crate::codegen::OP_CALL_FN, // [spec/render_spec.toml:447]
            "I2F" => crate::codegen::OP_I2F, // [spec/render_spec.toml:453]
            "F2I" => crate::codegen::OP_F2I, // [spec/render_spec.toml:459]
            "SHAKE" => crate::codegen::OP_SHAKE, // [spec/render_spec.toml:465]
            "CAMERA" => crate::codegen::OP_CAMERA, // [spec/render_spec.toml:471]
            "MUSIC_VOL" => crate::codegen::OP_MUSIC_VOL, // [spec/render_spec.toml:477]
            "SAVE" => crate::codegen::OP_SAVE, // [spec/render_spec.toml:483]
            "SAVED" => crate::codegen::OP_SAVED, // [spec/render_spec.toml:489]
            "DIST" => crate::codegen::OP_DIST, // [spec/render_spec.toml:495]
            "ATAN2" => crate::codegen::OP_ATAN2, // [spec/render_spec.toml:501]
            "CAM_X" => crate::codegen::OP_CAM_X, // [spec/render_spec.toml:507]
            "CAM_Y" => crate::codegen::OP_CAM_Y, // [spec/render_spec.toml:513]
            "SWEPT" => crate::codegen::OP_SWEPT, // [spec/render_spec.toml:519]
            "COLLIDE_MASK" => crate::codegen::OP_COLLIDE_MASK, // [spec/render_spec.toml:525]
            "FOR_MASK_BGN" => crate::codegen::OP_FOR_MASK_BGN, // [spec/render_spec.toml:531]
            "FOR_MASK_ADV" => crate::codegen::OP_FOR_MASK_ADV, // [spec/render_spec.toml:537]
            "FSM_NEXT" => crate::codegen::OP_FSM_NEXT, // [spec/render_spec.toml:543]
            "SEL" => crate::codegen::OP_SEL, // [spec/render_spec.toml:549]
            "LD_GARR" => crate::codegen::OP_LD_GARR, // [spec/render_spec.toml:555]
            "ST_GARR" => crate::codegen::OP_ST_GARR, // [spec/render_spec.toml:561]
            "LD_EARR" => crate::codegen::OP_LD_EARR, // [spec/render_spec.toml:567]
            "ST_EARR" => crate::codegen::OP_ST_EARR, // [spec/render_spec.toml:573]
            "DUP" => crate::codegen::OP_DUP, // [spec/render_spec.toml:579]
            "CAM3" => crate::codegen::OP_CAM3, // [spec/render_spec.toml:585]
            "PROJ3" => crate::codegen::OP_PROJ3, // [spec/render_spec.toml:591]
            "PROJ_X" => crate::codegen::OP_PROJ_X, // [spec/render_spec.toml:597]
            "PROJ_Y" => crate::codegen::OP_PROJ_Y, // [spec/render_spec.toml:603]
            "PROJ_OK" => crate::codegen::OP_PROJ_OK, // [spec/render_spec.toml:609]
            "DRAW3D" => crate::codegen::OP_DRAW3D, // [spec/render_spec.toml:615]
            "QUAT_AA" => crate::codegen::OP_QUAT_AA, // [spec/render_spec.toml:621]
            "Q_MUL" => crate::codegen::OP_Q_MUL, // [spec/render_spec.toml:627]
            "M4_QT" => crate::codegen::OP_M4_QT, // [spec/render_spec.toml:633]
            "M4_MUL" => crate::codegen::OP_M4_MUL, // [spec/render_spec.toml:639]
            "SKIN3" => crate::codegen::OP_SKIN3, // [spec/render_spec.toml:645]
            "DRAW3DI" => crate::codegen::OP_DRAW3DI, // [spec/render_spec.toml:651]
            "RET_V" => crate::codegen::OP_RET_V, // [spec/render_spec.toml:657]
            "RET_GET" => crate::codegen::OP_RET_GET, // [spec/render_spec.toml:663]
            "ITER_POP" => crate::codegen::OP_ITER_POP, // [spec/render_spec.toml:669]
            "KEY_EDGE" => crate::codegen::OP_KEY_EDGE, // [spec/render_spec.toml:675]
            "DIST_NEAR" => crate::codegen::OP_DIST_NEAR, // [spec/render_spec.toml:681]
            "M4_LOOK" => crate::codegen::OP_M4_LOOK, // [spec/render_spec.toml:687]
            "F32_ADD" => crate::codegen::OP_F32_ADD, // [spec/render_spec.toml:693]
            "F32_SUB" => crate::codegen::OP_F32_SUB, // [spec/render_spec.toml:699]
            "F32_MUL" => crate::codegen::OP_F32_MUL, // [spec/render_spec.toml:705]
            "F32_DIV" => crate::codegen::OP_F32_DIV, // [spec/render_spec.toml:711]
            "F32_SQRT" => crate::codegen::OP_F32_SQRT, // [spec/render_spec.toml:717]
            "F32_EQ" => crate::codegen::OP_F32_EQ, // [spec/render_spec.toml:723]
            "F32_NE" => crate::codegen::OP_F32_NE, // [spec/render_spec.toml:729]
            "F32_LT" => crate::codegen::OP_F32_LT, // [spec/render_spec.toml:735]
            "F32_GT" => crate::codegen::OP_F32_GT, // [spec/render_spec.toml:741]
            "F32_LE" => crate::codegen::OP_F32_LE, // [spec/render_spec.toml:747]
            "F32_GE" => crate::codegen::OP_F32_GE, // [spec/render_spec.toml:753]
            "I2F32" => crate::codegen::OP_I2F32, // [spec/render_spec.toml:759]
            "F322I" => crate::codegen::OP_F322I, // [spec/render_spec.toml:765]
            "FIX2F32" => crate::codegen::OP_FIX2F32, // [spec/render_spec.toml:771]
            "F322FIX" => crate::codegen::OP_F322FIX, // [spec/render_spec.toml:777]
            "FMA_F32" => crate::codegen::OP_FMA_F32, // [spec/render_spec.toml:791]
            "ROTOR_MUL" => crate::codegen::OP_ROTOR_MUL, // [spec/render_spec.toml:804]
            "ROTOR_PT" => crate::codegen::OP_ROTOR_PT, // [spec/render_spec.toml:810]
            "ROTOR_NRM" => crate::codegen::OP_ROTOR_NRM, // [spec/render_spec.toml:816]
            "PL_PUSH" => crate::codegen::OP_PL_PUSH, // [spec/render_spec.toml:822]
            "PL_REM" => crate::codegen::OP_PL_REM, // [spec/render_spec.toml:828]
            "PL_LEN" => crate::codegen::OP_PL_LEN, // [spec/render_spec.toml:834]
            "PL_LD" => crate::codegen::OP_PL_LD, // [spec/render_spec.toml:840]
            "PL_ST" => crate::codegen::OP_PL_ST, // [spec/render_spec.toml:846]
            "PL_FOR_BGN" => crate::codegen::OP_PL_FOR_BGN, // [spec/render_spec.toml:852]
            "PL_FOR_ADV" => crate::codegen::OP_PL_FOR_ADV, // [spec/render_spec.toml:858]
            "AGG" => crate::codegen::OP_AGG, // [spec/render_spec.toml:864]
            "TEX_SET" => crate::codegen::OP_TEX_SET, // [spec/render_spec.toml:870]
            "PSORT" => crate::codegen::OP_PSORT, // [spec/render_spec.toml:885]
            "M_PUT" => crate::codegen::OP_M_PUT, // [spec/render_spec.toml:891]
            "M_GET" => crate::codegen::OP_M_GET, // [spec/render_spec.toml:897]
            "M_DEL" => crate::codegen::OP_M_DEL, // [spec/render_spec.toml:903]
            "M_LEN" => crate::codegen::OP_M_LEN, // [spec/render_spec.toml:909]
            "RAY" => crate::codegen::OP_RAY, // [spec/render_spec.toml:915]
            "RAY_X" => crate::codegen::OP_RAY_X, // [spec/render_spec.toml:921]
            "RAY_Y" => crate::codegen::OP_RAY_Y, // [spec/render_spec.toml:927]
            "ASTAR" => crate::codegen::OP_ASTAR, // [spec/render_spec.toml:933]
            "FRAME" => crate::codegen::OP_FRAME, // [spec/render_spec.toml:939]
            "DRAW_NUMZ" => crate::codegen::OP_DRAW_NUMZ, // [spec/render_spec.toml:945]
            "NOISE1" => crate::codegen::OP_NOISE1, // [spec/render_spec.toml:951]
            "NOISE2" => crate::codegen::OP_NOISE2, // [spec/render_spec.toml:957]
            "M_NEXT" => crate::codegen::OP_M_NEXT, // [spec/render_spec.toml:963]
            "M_NEXT_V" => crate::codegen::OP_M_NEXT_V, // [spec/render_spec.toml:969]
            "M_NEXT_C" => crate::codegen::OP_M_NEXT_C, // [spec/render_spec.toml:975]
            "QPUSH" => crate::codegen::OP_QPUSH, // [spec/render_spec.toml:981]
            "QPOP" => crate::codegen::OP_QPOP, // [spec/render_spec.toml:987]
            "QLEN" => crate::codegen::OP_QLEN, // [spec/render_spec.toml:993]
            "SPUSH" => crate::codegen::OP_SPUSH, // [spec/render_spec.toml:999]
            "SPOP" => crate::codegen::OP_SPOP, // [spec/render_spec.toml:1005]
            "SLEN" => crate::codegen::OP_SLEN, // [spec/render_spec.toml:1011]
            "SPEEK" => crate::codegen::OP_SPEEK, // [spec/render_spec.toml:1017]
            "AFILL" => crate::codegen::OP_AFILL, // [spec/render_spec.toml:1023]
            "ACOPY" => crate::codegen::OP_ACOPY, // [spec/render_spec.toml:1029]
            "ASHUF" => crate::codegen::OP_ASHUF, // [spec/render_spec.toml:1035]
            "AFIND" => crate::codegen::OP_AFIND, // [spec/render_spec.toml:1041]
            "ACOUNT" => crate::codegen::OP_ACOUNT, // [spec/render_spec.toml:1047]
            "F64_ADD" => crate::codegen::OP_F64_ADD, // [spec/render_spec.toml:1053]
            "F64_SUB" => crate::codegen::OP_F64_SUB, // [spec/render_spec.toml:1059]
            "F64_MUL" => crate::codegen::OP_F64_MUL, // [spec/render_spec.toml:1065]
            "F64_DIV" => crate::codegen::OP_F64_DIV, // [spec/render_spec.toml:1071]
            "F64_SQRT" => crate::codegen::OP_F64_SQRT, // [spec/render_spec.toml:1077]
            "F64_EQ" => crate::codegen::OP_F64_EQ, // [spec/render_spec.toml:1083]
            "F64_NE" => crate::codegen::OP_F64_NE, // [spec/render_spec.toml:1089]
            "F64_LT" => crate::codegen::OP_F64_LT, // [spec/render_spec.toml:1095]
            "F64_GT" => crate::codegen::OP_F64_GT, // [spec/render_spec.toml:1101]
            "F64_LE" => crate::codegen::OP_F64_LE, // [spec/render_spec.toml:1107]
            "F64_GE" => crate::codegen::OP_F64_GE, // [spec/render_spec.toml:1113]
            "F64_SIN" => crate::codegen::OP_F64_SIN, // [spec/render_spec.toml:1119]
            "F64_COS" => crate::codegen::OP_F64_COS, // [spec/render_spec.toml:1125]
            "MATH_EXT" => crate::codegen::OP_MATH_EXT, // [spec/render_spec.toml:1137]
            "PUSH64" => crate::codegen::OP_PUSH64, // [spec/render_spec.toml:1147]
            "I2F64" => crate::codegen::OP_I2F64, // [spec/render_spec.toml:1153]
            "F642I" => crate::codegen::OP_F642I, // [spec/render_spec.toml:1159]
            "FIX2F64" => crate::codegen::OP_FIX2F64, // [spec/render_spec.toml:1165]
            "F642FIX" => crate::codegen::OP_F642FIX, // [spec/render_spec.toml:1171]
            "F322F64" => crate::codegen::OP_F322F64, // [spec/render_spec.toml:1177]
            "F642F32" => crate::codegen::OP_F642F32, // [spec/render_spec.toml:1183]
            "VEC4F_ADD" => crate::codegen::OP_VEC4F_ADD, // [spec/render_spec.toml:1189]
            "VEC4F_SUB" => crate::codegen::OP_VEC4F_SUB, // [spec/render_spec.toml:1195]
            "VEC4F_MUL" => crate::codegen::OP_VEC4F_MUL, // [spec/render_spec.toml:1201]
            "VEC4F_DOT" => crate::codegen::OP_VEC4F_DOT, // [spec/render_spec.toml:1207]
            "VEC4U_ADD" => crate::codegen::OP_VEC4U_ADD, // [spec/render_spec.toml:1213]
            "VEC4U_PACK" => crate::codegen::OP_VEC4U_PACK, // [spec/render_spec.toml:1219]
            "VEC4U_UNPACK" => crate::codegen::OP_VEC4U_UNPACK, // [spec/render_spec.toml:1225]
            "TRY" => crate::codegen::OP_TRY, // [spec/render_spec.toml:1231]
            "TRY_END" => crate::codegen::OP_TRY_END, // [spec/render_spec.toml:1237]
            "THROW" => crate::codegen::OP_THROW, // [spec/render_spec.toml:1243]
            "DROP" => crate::codegen::OP_DROP, // [spec/render_spec.toml:1249]
            "PL_LD64" => crate::codegen::OP_PL_LD64, // [spec/render_spec.toml:1255]
            "PL_ST64" => crate::codegen::OP_PL_ST64, // [spec/render_spec.toml:1261]
            "SEL_W" => crate::codegen::OP_SEL_W, // [spec/render_spec.toml:1267]
            "VEC4F_DIV" => crate::codegen::OP_VEC4F_DIV, // [spec/render_spec.toml:1273]
            "PL_LD4" => crate::codegen::OP_PL_LD4, // [spec/render_spec.toml:1279]
            "PL_ST4" => crate::codegen::OP_PL_ST4, // [spec/render_spec.toml:1285]
            "SPATSCAN" => crate::codegen::OP_SPATSCAN, // [spec/render_spec.toml:1291]
            "AREAD" => crate::codegen::OP_AREAD, // [spec/render_spec.toml:1297]
            "SPATSCAN_MERGED" => crate::codegen::OP_SPATSCAN_MERGED, // [spec/render_spec.toml:1303]
            "DRAW3DIT" => crate::codegen::OP_DRAW3DIT, // [spec/render_spec.toml:1309]
            "I64_ADD" => crate::codegen::OP_I64_ADD, // [spec/render_spec.toml:1315]
            "I64_SUB" => crate::codegen::OP_I64_SUB, // [spec/render_spec.toml:1321]
            "I64_MUL" => crate::codegen::OP_I64_MUL, // [spec/render_spec.toml:1327]
            "I64_DIV_S" => crate::codegen::OP_I64_DIV_S, // [spec/render_spec.toml:1333]
            "I64_DIV_U" => crate::codegen::OP_I64_DIV_U, // [spec/render_spec.toml:1339]
            "I64_MOD_S" => crate::codegen::OP_I64_MOD_S, // [spec/render_spec.toml:1345]
            "I64_MOD_U" => crate::codegen::OP_I64_MOD_U, // [spec/render_spec.toml:1351]
            "I64_NEG" => crate::codegen::OP_I64_NEG, // [spec/render_spec.toml:1357]
            "I64_SHL" => crate::codegen::OP_I64_SHL, // [spec/render_spec.toml:1363]
            "I64_SHR_S" => crate::codegen::OP_I64_SHR_S, // [spec/render_spec.toml:1369]
            "I64_SHR_U" => crate::codegen::OP_I64_SHR_U, // [spec/render_spec.toml:1375]
            "I64_AND" => crate::codegen::OP_I64_AND, // [spec/render_spec.toml:1381]
            "I64_OR" => crate::codegen::OP_I64_OR, // [spec/render_spec.toml:1387]
            "I64_XOR" => crate::codegen::OP_I64_XOR, // [spec/render_spec.toml:1393]
            "I64_EQ" => crate::codegen::OP_I64_EQ, // [spec/render_spec.toml:1399]
            "I64_NE" => crate::codegen::OP_I64_NE, // [spec/render_spec.toml:1405]
            "I64_LT_S" => crate::codegen::OP_I64_LT_S, // [spec/render_spec.toml:1411]
            "I64_LT_U" => crate::codegen::OP_I64_LT_U, // [spec/render_spec.toml:1417]
            "I64_GT_S" => crate::codegen::OP_I64_GT_S, // [spec/render_spec.toml:1423]
            "I64_GT_U" => crate::codegen::OP_I64_GT_U, // [spec/render_spec.toml:1429]
            "I64_LE_S" => crate::codegen::OP_I64_LE_S, // [spec/render_spec.toml:1435]
            "I64_LE_U" => crate::codegen::OP_I64_LE_U, // [spec/render_spec.toml:1441]
            "I64_GE_S" => crate::codegen::OP_I64_GE_S, // [spec/render_spec.toml:1447]
            "I64_GE_U" => crate::codegen::OP_I64_GE_U, // [spec/render_spec.toml:1453]
            "I2I64" => crate::codegen::OP_I2I64, // [spec/render_spec.toml:1459]
            "I642I" => crate::codegen::OP_I642I, // [spec/render_spec.toml:1465]
            "U2I64" => crate::codegen::OP_U2I64, // [spec/render_spec.toml:1471]
            "F642I64" => crate::codegen::OP_F642I64, // [spec/render_spec.toml:1477]
            "I642F64" => crate::codegen::OP_I642F64, // [spec/render_spec.toml:1483]
            "U642F64" => crate::codegen::OP_U642F64, // [spec/render_spec.toml:1489]
            "F642U64" => crate::codegen::OP_F642U64, // [spec/render_spec.toml:1495]
            "DRAWQ" => crate::codegen::OP_DRAWQ, // [spec/render_spec.toml:1501]
            "DRAWQ_OBOX" => crate::codegen::OP_DRAWQ_OBOX, // [spec/render_spec.toml:1512]
            "DRAWQ_TMESH" => crate::codegen::OP_DRAWQ_TMESH, // [spec/render_spec.toml:1522]
            "DRAWQ_TERRAIN" => crate::codegen::OP_DRAWQ_TERRAIN, // [spec/render_spec.toml:1532]
            "DRAWQ_LIGHT" => crate::codegen::OP_DRAWQ_LIGHT, // [spec/render_spec.toml:1542]
            "DRAWQ_SPOT" => crate::codegen::OP_DRAWQ_SPOT, // [spec/render_spec.toml:1562]
            "DRAWQ_SUN" => crate::codegen::OP_DRAWQ_SUN, // [spec/render_spec.toml:1572]
            "PHYS_RESET" => crate::codegen::OP_PHYS_RESET, // [spec/render_spec.toml:1582]
            "PHYS_ADD_BOX" => crate::codegen::OP_PHYS_ADD_BOX, // [spec/render_spec.toml:1588]
            "PHYS_ADD_SPHERE" => crate::codegen::OP_PHYS_ADD_SPHERE, // [spec/render_spec.toml:1594]
            "PHYS_ADD_CAPSULE" => crate::codegen::OP_PHYS_ADD_CAPSULE, // [spec/render_spec.toml:1600]
            "PHYS_OVERLAP" => crate::codegen::OP_PHYS_OVERLAP, // [spec/render_spec.toml:1606]
            "PHYS_RAY" => crate::codegen::OP_PHYS_RAY, // [spec/render_spec.toml:1612]
            "PHYS_HIT" => crate::codegen::OP_PHYS_HIT, // [spec/render_spec.toml:1618]
            "PHYS_RAY_HIT" => crate::codegen::OP_PHYS_RAY_HIT, // [spec/render_spec.toml:1624]
            "PHYS_STATUS" => crate::codegen::OP_PHYS_STATUS, // [spec/render_spec.toml:1630]
            "PHYS_GRAVITY" => crate::codegen::OP_PHYS_GRAVITY, // [spec/render_spec.toml:1649]
            "PHYS_ADD_BODY" => crate::codegen::OP_PHYS_ADD_BODY, // [spec/render_spec.toml:1655]
            "PHYS_BODY" => crate::codegen::OP_PHYS_BODY, // [spec/render_spec.toml:1661]
            "STR_SET" => crate::codegen::OP_STR_SET, // [spec/render_spec.toml:1680]
            "STR_APPEND" => crate::codegen::OP_STR_APPEND, // [spec/render_spec.toml:1686]
            "STR_CLEAR" => crate::codegen::OP_STR_CLEAR, // [spec/render_spec.toml:1692]
            "STR_INT" => crate::codegen::OP_STR_INT, // [spec/render_spec.toml:1698]
            "AUDIO_RESET" => crate::codegen::OP_AUDIO_RESET, // [spec/render_spec.toml:1718]
            "AUDIO_LOAD" => crate::codegen::OP_AUDIO_LOAD, // [spec/render_spec.toml:1724]
            "AUDIO_PLAY" => crate::codegen::OP_AUDIO_PLAY, // [spec/render_spec.toml:1730]
            "AUDIO_STOP" => crate::codegen::OP_AUDIO_STOP, // [spec/render_spec.toml:1736]
            "AUDIO_GAIN" => crate::codegen::OP_AUDIO_GAIN, // [spec/render_spec.toml:1742]
            "AUDIO_MIX" => crate::codegen::OP_AUDIO_MIX, // [spec/render_spec.toml:1748]
            "AUDIO_PLAY_AT" => crate::codegen::OP_AUDIO_PLAY_AT, // [spec/render_spec.toml:1765]
            "AUDIO_LISTENER" => crate::codegen::OP_AUDIO_LISTENER, // [spec/render_spec.toml:1771]
            "LIGHT_RADIUS" => crate::codegen::OP_LIGHT_RADIUS, // [spec/render_spec.toml:1790]
            "SHADOW_PCSS" => crate::codegen::OP_SHADOW_PCSS, // [spec/render_spec.toml:1796]
            "SHADOW_CASTERS" => crate::codegen::OP_SHADOW_CASTERS, // [spec/render_spec.toml:1808]
            "DD_FMA" => crate::codegen::OP_DD_FMA, // [spec/render_spec.toml:1818]
            "RET_DD" => crate::codegen::OP_RET_DD, // [spec/render_spec.toml:1824]
            "RET_GET_DD" => crate::codegen::OP_RET_GET_DD, // [spec/render_spec.toml:1830]
            "I64_FROM_FIXED" => crate::codegen::OP_I64_FROM_FIXED, // [spec/render_spec.toml:1839]
            "DD_FROM_Q32" => crate::codegen::OP_DD_FROM_Q32, // [spec/render_spec.toml:1851]
            "Q32_FROM_DD" => crate::codegen::OP_Q32_FROM_DD, // [spec/render_spec.toml:1857]
            "SIM_SEED" => crate::codegen::OP_SIM_SEED, // [spec/render_spec.toml:1866]
            "SIM_RANDOM" => crate::codegen::OP_SIM_RANDOM, // [spec/render_spec.toml:1872]
            "SIM_RNG_U32" => crate::codegen::OP_SIM_RNG_U32, // [spec/render_spec.toml:1878]
            "SIM_CLOCK" => crate::codegen::OP_SIM_CLOCK, // [spec/render_spec.toml:1884]
            "SIM_MATH" => crate::codegen::OP_SIM_MATH, // [spec/render_spec.toml:1890]
            "SIM_GRID" => crate::codegen::OP_SIM_GRID, // [spec/render_spec.toml:1896]
            "DOM_OP" => crate::codegen::OP_DOM_OP, // [spec/render_spec.toml:1905]
            "LUA_OP" => crate::codegen::OP_LUA_OP, // [spec/render_spec.toml:1914]
            _ => panic!("{} has no codegen::OP_* constant — the spec and codegen.rs drifted (regenerate + rewire)", spec.name),
        };
        assert_eq!(
            spec.code, actual,
            "[spec/render_spec.toml:{}] opcode {} and codegen's OP_{} must agree — edit one of them",
            spec.spec_line, spec.name, spec.name
        );
    }
}

/// every spec opcode's sig() triple IS the manifest's `form` (the wire's
/// immediate shape — a spec edit that forgot the emit-side read_k walk
/// fires here at the first decode)
#[test]
fn opcodes_sig_forms_are_the_spec() {
    for spec in OPCODES {
        let (a, b, c) = crate::codegen::sig(spec.code);
        let got = [crate::gen_opcodes::opk_name(a), crate::gen_opcodes::opk_name(b), crate::gen_opcodes::opk_name(c)];
        assert_eq!(
            got.as_slice(), spec.form,
            "[spec/render_spec.toml:{}] opcode {} sig form drifted from the manifest — the emit/decode walks disagree",
            spec.spec_line, spec.name
        );
    }
}

/// the disasm mnemonic table is injective over the vocabulary — two ops
/// sharing a mnemonic would make disassembly ambiguous
#[test]
fn opcodes_mnemonics_stay_unique() {
    let mut seen = std::collections::HashSet::new();
    for spec in OPCODES {
        let m = crate::gen_opcodes::opname(spec.code);
        assert!(
            seen.insert(m),
            "two opcodes share the disasm mnemonic '{}' — disassembly is ambiguous (spec lines name them)",
            m
        );
        assert_eq!(m, spec.disasm, "[spec/render_spec.toml:{}] opcode {} mnemonic drifted", spec.spec_line, spec.name);
    }
}

/// the tier's word is law: "all"/"c"/"llvm" opcodes MUST have the arm
/// in the named backend source (string-pin through include_str! — the
/// same law the DRAWQ libyte needle uses)
#[test]
fn opcodes_tier_pins_the_backends() {
    let cbackend_src = include_str!("opt/cbackend.rs");
    let llvm_src = include_str!("opt/llvm_backend.rs");
    for spec in OPCODES {
        let c = format!("OP_{}", spec.name);
        match spec.tier {
            "all" => {
                assert!(cbackend_src.contains(&c), "[spec/render_spec.toml:{}] opcode {} is tier all but opt/cbackend.rs has no OP_{} arm", spec.spec_line, spec.name, spec.name);
                assert!(llvm_src.contains(&c), "[spec/render_spec.toml:{}] opcode {} is tier all but opt/llvm_backend.rs has no OP_{} arm", spec.spec_line, spec.name, spec.name);
            }
            "c" => {
                assert!(cbackend_src.contains(&c), "[spec/render_spec.toml:{}] opcode {} is tier c but opt/cbackend.rs has no OP_{} arm", spec.spec_line, spec.name, spec.name);
            }
            "llvm" => {
                assert!(llvm_src.contains(&c), "[spec/render_spec.toml:{}] opcode {} is tier llvm but opt/llvm_backend.rs has no OP_{} arm", spec.spec_line, spec.name, spec.name);
            }
            "bridge" => {} // the bridge snippet path — no inline arm to pin
            _ => panic!("unknown tier '{}' — the spec validated this at build time", spec.tier),
        }
    }
}

/// [spec/render_spec.toml:1501] DRAWQ pops 6 stack values — the arity the VM AND both AOT backends must implement
#[test]
fn opcode_drawq_arity_is_the_spec() {
    let spec = opcode("DRAWQ").expect("the spec declares DRAWQ");
    assert_eq!(spec.stack_pop.len(), 6, "[spec/render_spec.toml:1501] the stack arity is wire-visible — changing it bumps wire_min_ver");
}

/// [spec/render_spec.toml:1501] DRAWQ carts force wire v18 — libyte.rs's version gate must return exactly that
#[test]
fn opcode_drawq_wire_min_ver_pins_libyte() {
    let spec = opcode("DRAWQ").expect("the spec declares DRAWQ");
    let needle = format!(
        "if code.instrs.iter().any(|i| i.op == crate::codegen::OP_DRAWQ) {{\n            return {};",
        spec.wire_min_ver
    );
    let libyte_src = include_str!("libyte.rs");
    assert!(
        libyte_src.contains(&needle),
        "libyte.rs's DRAWQ version gate no longer returns 18 for OP_DRAWQ — update the spec or libyte.rs (they must move together)",
    );
}

/// [spec/render_spec.toml:1512] DRAWQ_OBOX pops 10 stack values — the arity the VM AND both AOT backends must implement
#[test]
fn opcode_drawq_obox_arity_is_the_spec() {
    let spec = opcode("DRAWQ_OBOX").expect("the spec declares DRAWQ_OBOX");
    assert_eq!(spec.stack_pop.len(), 10, "[spec/render_spec.toml:1512] the stack arity is wire-visible — changing it bumps wire_min_ver");
}

/// [spec/render_spec.toml:1522] DRAWQ_TMESH pops 9 stack values — the arity the VM AND both AOT backends must implement
#[test]
fn opcode_drawq_tmesh_arity_is_the_spec() {
    let spec = opcode("DRAWQ_TMESH").expect("the spec declares DRAWQ_TMESH");
    assert_eq!(spec.stack_pop.len(), 9, "[spec/render_spec.toml:1522] the stack arity is wire-visible — changing it bumps wire_min_ver");
}

/// [spec/render_spec.toml:1532] DRAWQ_TERRAIN pops 9 stack values — the arity the VM AND both AOT backends must implement
#[test]
fn opcode_drawq_terrain_arity_is_the_spec() {
    let spec = opcode("DRAWQ_TERRAIN").expect("the spec declares DRAWQ_TERRAIN");
    assert_eq!(spec.stack_pop.len(), 9, "[spec/render_spec.toml:1532] the stack arity is wire-visible — changing it bumps wire_min_ver");
}

/// [spec/render_spec.toml:1542] DRAWQ_LIGHT pops 7 stack values — the arity the VM AND both AOT backends must implement
#[test]
fn opcode_drawq_light_arity_is_the_spec() {
    let spec = opcode("DRAWQ_LIGHT").expect("the spec declares DRAWQ_LIGHT");
    assert_eq!(spec.stack_pop.len(), 7, "[spec/render_spec.toml:1542] the stack arity is wire-visible — changing it bumps wire_min_ver");
}

/// [spec/render_spec.toml:1562] DRAWQ_SPOT pops 13 stack values — the arity the VM AND both AOT backends must implement
#[test]
fn opcode_drawq_spot_arity_is_the_spec() {
    let spec = opcode("DRAWQ_SPOT").expect("the spec declares DRAWQ_SPOT");
    assert_eq!(spec.stack_pop.len(), 13, "[spec/render_spec.toml:1562] the stack arity is wire-visible — changing it bumps wire_min_ver");
}

/// [spec/render_spec.toml:1572] DRAWQ_SUN pops 5 stack values — the arity the VM AND both AOT backends must implement
#[test]
fn opcode_drawq_sun_arity_is_the_spec() {
    let spec = opcode("DRAWQ_SUN").expect("the spec declares DRAWQ_SUN");
    assert_eq!(spec.stack_pop.len(), 5, "[spec/render_spec.toml:1572] the stack arity is wire-visible — changing it bumps wire_min_ver");
}

// ---------------------------------------------------------------------------
// [[primitive]] gates — round-trips + the Rust<->Zig registry pin
// ---------------------------------------------------------------------------
#[test]
fn primitives_round_trip_name_wire() {
    for k in PrimKind::ALL {
        // name -> from_name -> wire_byte -> the same kind
        let back = PrimKind::from_name(k.name())
            .unwrap_or_else(|| panic!("from_name({}) lost the kind", k.name()));
        assert_eq!(back, k);
        assert_eq!(back.wire_byte(), k.wire_byte());
    }
}

#[test]
fn primitive_wire_bytes_unique() {
    let mut seen = std::collections::HashSet::new();
    for k in PrimKind::ALL {
        assert!(seen.insert(k.wire_byte()), "duplicate wire byte {} — the spec refuses this at build time", k.wire_byte());
    }
}

/// THE cross-layer pin: the Rust registry and the Zig registry are
/// generated from the same spec, but this test re-reads the COMMITTED
/// Zig file off disk and compares hashes + wire bytes — a half-regenerated
/// tree (one file stale) fails HERE, before any gate renders a pixel.
#[test]
fn primitives_pin_the_zig_registry() {
    let zig = include_str!("../../runtime/src/gen_spec_registry.zig");
    assert!(
        zig.contains(&format!("pub const SPEC_HASH: u64 = {:#x};", SPEC_HASH)),
        "SPEC_HASH drifted between the Rust and Zig registries — run `cargo build` (the generator writes both) and commit the pair",
    );
    for k in PrimKind::ALL {
        // the Zig registry row carries `.name = "...", .wire = N,`
        let pin = format!(".name = \"{}\", .wire = {},", k.name(), k.wire_byte());
        assert!(zig.contains(&pin), "the Zig registry has no '{}' row with wire {} — regenerate (cargo build) and commit both sides", k.name(), k.wire_byte());
    }
}

/// the opcode table's cross-layer pin: every spec opcode's row must be
/// in the COMMITTED Zig registry with the same wire byte (a stale Zig
/// side fails here, not at a decoded instr)
#[test]
fn opcodes_pin_the_zig_registry() {
    let zig = include_str!("../../runtime/src/gen_spec_registry.zig");
    for spec in OPCODES {
        let pin = format!(".name = \"{}\", .code = {},", spec.name, spec.code);
        assert!(
            zig.contains(&pin),
            "the Zig registry has no '{}' row with code {} — run `cargo build` (the generator writes both) and commit the pair",
            spec.name, spec.code
        );
    }
}

// ---------------------------------------------------------------------------
// [[host_intrinsic]] gates — the host ABI's cross-layer pin
// ---------------------------------------------------------------------------
/// the host ABI's cross-layer pin: the COMMITTED Zig registry must carry
/// the same HOST_ABI_HASH and every spec row (a stale either side fails
/// here — a host integration never binds a drifted export)
#[test]
fn host_intrinsics_pin_the_zig_registry() {
    let zig = include_str!("../../runtime/src/gen_host_abi.zig");
    assert!(
        zig.contains(&format!("pub const HOST_ABI_HASH: u64 = {:#x};", HOST_ABI_HASH)),
        "HOST_ABI_HASH drifted between the Rust and Zig host registries — run `cargo build` and commit the pair",
    );
    for name in HOST_INTRINSIC_NAMES {
        let pin = format!(".name = \"{}\", ", name);
        assert!(
            zig.contains(&pin),
            "the Zig host-ABI registry has no '{}' row — run `cargo build` (the generator writes both) and commit the pair",
            name
        );
    }
}

// ---------------------------------------------------------------------------
// [[style_node]] gates — boundary probes through the REAL parser
// (auto-derived from the spec's numeric limits + the explicit probe lists)
// ---------------------------------------------------------------------------
/// [spec/render_spec.toml:2172] style_node light — the declared limits ARE the parser's
#[test]
fn style_node_light_probes() {
    // max_bands = 8: 8 ascending bands parse, 9 refuse
    assert_ok("light: cel 0.11 0.22 0.33 0.44 0.56 0.67 0.78 0.89;", "max_bands chain");
    assert_refused("light: cel 0.10 0.20 0.30 0.40 0.50 0.60 0.70 0.80 0.90;", "max_bands + 1", "max");
    assert_refused("light: cel 0.5 0.5;", "spec probe_refused", "cel");
    assert_refused("light: bogus 0.5;", "spec probe_refused", "cel");
}

/// [spec/render_spec.toml:2185] style_node sun — the declared limits ARE the parser's
#[test]
fn style_node_sun_probes() {
    assert_refused("sun: 0 0 0;", "spec probe_refused", "sun");
}

/// [spec/render_spec.toml:2194] style_node ramp — the declared limits ARE the parser's
#[test]
fn style_node_ramp_probes() {
}

/// [spec/render_spec.toml:2200] style_node fog — the declared limits ARE the parser's
#[test]
fn style_node_fog_probes() {
    assert_refused("fog: 0x8090A8 6.0 5.0;", "spec probe_refused", "fog");
    assert_refused("fog: 0x8090A8 -1.0 5.0;", "spec probe_refused", "fog");
}

/// [spec/render_spec.toml:2210] style_node quantize — the declared limits ARE the parser's
#[test]
fn style_node_quantize_probes() {
    // levels 2..=256: both edges parse, both neighbors refuse
    assert_ok("quantize: 2;", "min_levels edge");
    assert_ok("quantize: 256;", "max_levels edge");
    assert_refused("quantize: 1;", "min_levels - 1", "quantize");
    assert_refused("quantize: 257;", "max_levels + 1", "quantize");
}

// ---------------------------------------------------------------------------
// the spec's own shape (a malformed manifest fails the BUILD, so these
// can only fail if build.rs and this file drifted apart)
// ---------------------------------------------------------------------------
#[test]
fn spec_shape_matches_the_manifest() {
    assert_eq!(PRIM_COUNT, 7);
    assert_eq!(STYLE_NODE_COUNT, 5);
    assert_eq!(OPCODE_COUNT, 279);
    assert_eq!(SPEC_FILE, "spec/render_spec.toml");
}

