//! lila_ssa.rs — LILA-SSA: the canonical, typed, versioned SSA interchange IR.
//!
//! Slice 1 (Sanad part 3) formalizes the one IR every language frontend
//! lowers into before `.libyte`/AOT execution:
//!
//!   .lila ──lexer/parser──▶ ast::Program ─┐
//!                                         ├─▶ lower_program ─▶ Module (LILA-SSA)
//!   .ts  ──front/lower───▶ ast::Program ──┘
//!   future C/Rust/LLVM frontends emit the same Module directly.
//!
//! The module carries a versioned binary format (`LSSA`, little-endian) and a
//! canonical JSON form (`"format":"LILA-SSA"`). Both encode the same Module
//! and round-trip without loss, so two frontends that produce the same
//! instructions produce byte-identical interchange files.
//!
//! # The vocabulary
//!
//! * typed SSA registers: each instruction defines one register `dst` with an
//!   explicit `SsaTy` (`f32`, `q32_32`, `i32`, `u32`, `u64`, `bool`, or the
//!   generational `handle`);
//! * strict IEEE-754 `f32` register operations (`f32_bin`, `f32_fma` for
//!   `OP_FMA_F32`) and `Q32.32` fixed-point operations (`q32_32` uses the
//!   shared integer register op set);
//! * generational `u32` handles `(gen << 16) | idx` over the bounded SimArena
//!   handle table (`HANDLE_SLOTS = 4096`, 16-bit generation, 16-bit index);
//! * state is addressed through typed fields (`global_load/store`,
//!   `field_load/store`) and the bounded arena (`arena_alloc/free/load/store`)
//!   — there is no addressable stack: the SSA register stack is bounded by
//!   `MAX_REGS_PER_FN`.
//!
//! # `verify`
//!
//! Before any Module may lower to `.libyte` or AOT, `verify()` checks:
//!
//! * SSA dominance (use after definition in the same block; block
//!   dominance; Phi definitions dominate the incoming edge predecessor);
//! * SSA single assignment (`E_SSA_DUP_REG`), defined registers
//!   (`E_SSA_UNDEF`), complete Phis (`E_SSA_UNINIT` / `E_SSA_PHI`);
//! * type safety of every instruction, terminator, call and return
//!   (`E_SSA_TYPE`);
//! * `canonF32` store discipline: every `f32` literal must already be the
//!   `canonF32` image (`-0.0 -> +0.0`, NaN -> `0x7FC00000`) and every `f32`
//!   store (`global_store`, `field_store`, `arena_store`) must consume a
//!   value whose definition is `const f32`, `canon_f32`, or a Phi whose
//!   inputs are canonical (`E_SSA_CANON_F32`);
//! * bounded generational handles and arena offsets (`E_SSA_HANDLE_TYPE`,
//!   `E_SSA_HANDLE_BOUNDS`, `E_SSA_ARENA`, `E_SSA_BOUNDS`, `E_SSA_STACK`).
//!
//! Every rejection is a named `E_SSA_*` diagnostic, never a silent drop.

use std::collections::{BTreeMap, HashMap};

use crate::ast::{self, AssignOp, BinOp, Expr, Stmt, Ty};

// ============================================================================
// constants
// ============================================================================

pub const SSA_VERSION: u16 = 1;
pub const SSA_MAGIC: [u8; 4] = *b"LSSA";
pub const SSA_FORMAT_NAME: &str = "LILA-SSA";

/// Bounded registries mirrored by the verifier and the SimArena ABI.
pub const MAX_ENTITIES: u32 = 4096;
pub const MAX_TFS: u32 = 4096;
pub const MAX_FNS: u32 = 1024;
pub const MAX_BLOCKS_PER_FN: u32 = 16384;
pub const MAX_REGS_PER_FN: u32 = 65536;
pub const MAX_REG_INDEX: u32 = 65535;
pub const MAX_DRAWQ_SLOTS: u32 = 16;

/// Generational u32 handle ABI: `(gen << 16) | idx`, idx < HANDLE_SLOTS.
pub const HANDLE_SLOTS: u32 = 4096;
pub const HANDLE_INDEX_BITS: u32 = 16;
pub const HANDLE_GEN_BITS: u32 = 16;
pub const HANDLE_INDEX_MASK: u32 = (1 << HANDLE_INDEX_BITS) - 1;
pub const HANDLE_GEN_MASK: u32 = (1 << HANDLE_GEN_BITS) - 1;

/// Bounded per-allocation arena span (bytes) and stack/register cap.
pub const ARENA_MAX_ALLOC: u32 = 65536;

/// Named verifier diagnostic codes. Every rejection uses one of these.
pub const E_VERSION: &str = "E_SSA_VERSION";
pub const E_FORMAT: &str = "E_SSA_FORMAT";
pub const E_BLOCK: &str = "E_SSA_BLOCK";
pub const E_DUP_REG: &str = "E_SSA_DUP_REG";
pub const E_UNDEF: &str = "E_SSA_UNDEF";
pub const E_DOMINANCE: &str = "E_SSA_DOMINANCE";
pub const E_TYPE: &str = "E_SSA_TYPE";
pub const E_UNINIT: &str = "E_SSA_UNINIT";
pub const E_CANON_F32: &str = "E_SSA_CANON_F32";
pub const E_HANDLE_TYPE: &str = "E_SSA_HANDLE_TYPE";
pub const E_HANDLE_BOUNDS: &str = "E_SSA_HANDLE_BOUNDS";
pub const E_BOUNDS: &str = "E_SSA_BOUNDS";
pub const E_ARENA: &str = "E_SSA_ARENA";
pub const E_STACK: &str = "E_SSA_STACK";
pub const E_PHI: &str = "E_SSA_PHI";
pub const E_UNKNOWN_BUILTIN: &str = "E_SSA_UNKNOWN_BUILTIN";

/// The canonical `canonF32` image (mirrors runtime/src/core.zig):
/// any NaN -> 0x7FC00000, -0.0 -> +0.0, everything else bit-exact.
pub fn canon_f32_bits(bits: u32) -> u32 {
    let exp = (bits >> 23) & 0xFF;
    let mant = bits & 0x007F_FFFF;
    if exp == 0xFF && mant != 0 {
        return 0x7FC0_0000;
    }
    if bits == 0x8000_0000 {
        return 0;
    }
    bits
}

pub fn canon_f32(x: f32) -> f32 {
    f32::from_bits(canon_f32_bits(x.to_bits()))
}

pub fn pack_handle(gen: u32, idx: u32) -> u32 {
    ((gen & HANDLE_GEN_MASK) << HANDLE_INDEX_BITS) | (idx & HANDLE_INDEX_MASK)
}

pub fn handle_index(h: u32) -> u32 {
    h & HANDLE_INDEX_MASK
}

pub fn handle_gen(h: u32) -> u32 {
    (h >> HANDLE_INDEX_BITS) & HANDLE_GEN_MASK
}

// ============================================================================
// types
// ============================================================================

pub type Reg = u32;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SsaTy {
    Void,
    F32,
    F64,
    Q32_32,
    I32,
    U32,
    U64,
    Bool,
    Handle,
}

impl SsaTy {
    pub fn tag(self) -> u8 {
        match self {
            SsaTy::Void => 0,
            SsaTy::F32 => 1,
            SsaTy::F64 => 8,
            SsaTy::Q32_32 => 2,
            SsaTy::I32 => 3,
            SsaTy::U32 => 4,
            SsaTy::U64 => 5,
            SsaTy::Bool => 6,
            SsaTy::Handle => 7,
        }
    }
    pub fn from_tag(t: u8) -> Option<SsaTy> {
        Some(match t {
            0 => SsaTy::Void,
            1 => SsaTy::F32,
            2 => SsaTy::Q32_32,
            3 => SsaTy::I32,
            4 => SsaTy::U32,
            5 => SsaTy::U64,
            6 => SsaTy::Bool,
            7 => SsaTy::Handle,
            8 => SsaTy::F64,
            _ => return None,
        })
    }
    pub fn name(self) -> &'static str {
        match self {
            SsaTy::Void => "void",
            SsaTy::F32 => "f32",
            SsaTy::F64 => "f64",
            SsaTy::Q32_32 => "q32_32",
            SsaTy::I32 => "i32",
            SsaTy::U32 => "u32",
            SsaTy::U64 => "u64",
            SsaTy::Bool => "bool",
            SsaTy::Handle => "handle",
        }
    }
    pub fn from_name(s: &str) -> Option<SsaTy> {
        Some(match s {
            "void" => SsaTy::Void,
            "f32" => SsaTy::F32,
            "f64" => SsaTy::F64,
            "q32_32" => SsaTy::Q32_32,
            "i32" => SsaTy::I32,
            "u32" => SsaTy::U32,
            "u64" => SsaTy::U64,
            "bool" => SsaTy::Bool,
            "handle" => SsaTy::Handle,
            _ => return None,
        })
    }
    pub fn is_scalar(self) -> bool {
        self != SsaTy::Void
    }
    pub fn is_num(self) -> bool {
        matches!(self, SsaTy::F32 | SsaTy::F64 | SsaTy::Q32_32 | SsaTy::I32 | SsaTy::U32 | SsaTy::U64)
    }
    pub fn byte_size(self) -> u32 {
        match self {
            SsaTy::Void => 0,
            SsaTy::F32 | SsaTy::I32 | SsaTy::U32 | SsaTy::Handle => 4,
            SsaTy::F64 | SsaTy::Q32_32 | SsaTy::U64 => 8,
            SsaTy::Bool => 1,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum F32Op { Add, Sub, Mul, Div }

impl F32Op {
    fn tag(self) -> u8 { match self { F32Op::Add => 0, F32Op::Sub => 1, F32Op::Mul => 2, F32Op::Div => 3 } }
    fn from_tag(t: u8) -> Option<Self> { Some(match t { 0 => F32Op::Add, 1 => F32Op::Sub, 2 => F32Op::Mul, 3 => F32Op::Div, _ => return None }) }
    fn name(self) -> &'static str { match self { F32Op::Add => "add", F32Op::Sub => "sub", F32Op::Mul => "mul", F32Op::Div => "div" } }
    fn from_name(s: &str) -> Option<Self> { Some(match s { "add" => F32Op::Add, "sub" => F32Op::Sub, "mul" => F32Op::Mul, "div" => F32Op::Div, _ => return None }) }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IntOp { Add, Sub, Mul, Div, Mod, And, Or, Xor, Shl, Shr }

impl IntOp {
    fn tag(self) -> u8 {
        match self {
            IntOp::Add => 0, IntOp::Sub => 1, IntOp::Mul => 2, IntOp::Div => 3, IntOp::Mod => 4,
            IntOp::And => 5, IntOp::Or => 6, IntOp::Xor => 7, IntOp::Shl => 8, IntOp::Shr => 9,
        }
    }
    fn from_tag(t: u8) -> Option<Self> {
        Some(match t {
            0 => IntOp::Add, 1 => IntOp::Sub, 2 => IntOp::Mul, 3 => IntOp::Div, 4 => IntOp::Mod,
            5 => IntOp::And, 6 => IntOp::Or, 7 => IntOp::Xor, 8 => IntOp::Shl, 9 => IntOp::Shr,
            _ => return None,
        })
    }
    fn name(self) -> &'static str {
        match self {
            IntOp::Add => "add", IntOp::Sub => "sub", IntOp::Mul => "mul", IntOp::Div => "div",
            IntOp::Mod => "mod", IntOp::And => "and", IntOp::Or => "or", IntOp::Xor => "xor",
            IntOp::Shl => "shl", IntOp::Shr => "shr",
        }
    }
    fn from_name(s: &str) -> Option<Self> {
        Some(match s {
            "add" => IntOp::Add, "sub" => IntOp::Sub, "mul" => IntOp::Mul, "div" => IntOp::Div,
            "mod" => IntOp::Mod, "and" => IntOp::And, "or" => IntOp::Or, "xor" => IntOp::Xor,
            "shl" => IntOp::Shl, "shr" => IntOp::Shr, _ => return None,
        })
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CmpOp { Eq, Ne, Lt, Gt, Le, Ge }

impl CmpOp {
    fn tag(self) -> u8 {
        match self { CmpOp::Eq => 0, CmpOp::Ne => 1, CmpOp::Lt => 2, CmpOp::Gt => 3, CmpOp::Le => 4, CmpOp::Ge => 5 }
    }
    fn from_tag(t: u8) -> Option<Self> {
        Some(match t { 0 => CmpOp::Eq, 1 => CmpOp::Ne, 2 => CmpOp::Lt, 3 => CmpOp::Gt, 4 => CmpOp::Le, 5 => CmpOp::Ge, _ => return None })
    }
    fn name(self) -> &'static str {
        match self { CmpOp::Eq => "eq", CmpOp::Ne => "ne", CmpOp::Lt => "lt", CmpOp::Gt => "gt", CmpOp::Le => "le", CmpOp::Ge => "ge" }
    }
    fn from_name(s: &str) -> Option<Self> {
        Some(match s { "eq" => CmpOp::Eq, "ne" => CmpOp::Ne, "lt" => CmpOp::Lt, "gt" => CmpOp::Gt, "le" => CmpOp::Le, "ge" => CmpOp::Ge, _ => return None })
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BoolOp { And, Or, Xor }

impl BoolOp {
    fn tag(self) -> u8 { match self { BoolOp::And => 0, BoolOp::Or => 1, BoolOp::Xor => 2 } }
    fn from_tag(t: u8) -> Option<Self> { Some(match t { 0 => BoolOp::And, 1 => BoolOp::Or, 2 => BoolOp::Xor, _ => return None }) }
    fn name(self) -> &'static str { match self { BoolOp::And => "and", BoolOp::Or => "or", BoolOp::Xor => "xor" } }
    fn from_name(s: &str) -> Option<Self> { Some(match s { "and" => BoolOp::And, "or" => BoolOp::Or, "xor" => BoolOp::Xor, _ => return None }) }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ConstVal {
    F32(u32),
    F64(u64),
    Q32_32(i64),
    I32(i32),
    U32(u32),
    U64(u64),
    Bool(bool),
    Handle(u32),
}

impl ConstVal {
    pub fn ty(self) -> SsaTy {
        match self {
            ConstVal::F32(_) => SsaTy::F32,
            ConstVal::F64(_) => SsaTy::F64,
            ConstVal::Q32_32(_) => SsaTy::Q32_32,
            ConstVal::I32(_) => SsaTy::I32,
            ConstVal::U32(_) => SsaTy::U32,
            ConstVal::U64(_) => SsaTy::U64,
            ConstVal::Bool(_) => SsaTy::Bool,
            ConstVal::Handle(_) => SsaTy::Handle,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum InstKind {
    Const(ConstVal),
    F32Bin { op: F32Op, lhs: Reg, rhs: Reg },
    F32Fma { a: Reg, b: Reg, c: Reg },
    CanonF32 { src: Reg },
    IntBin { op: IntOp, lhs: Reg, rhs: Reg },
    Cmp { op: CmpOp, lhs: Reg, rhs: Reg },
    BoolBin { op: BoolOp, lhs: Reg, rhs: Reg },
    Cast { src: Reg },
    GlobalLoad { tf: u32 },
    GlobalStore { tf: u32, val: Reg },
    FieldLoad { tf: u32, handle: Reg },
    FieldStore { tf: u32, handle: Reg, val: Reg },
    Spawn { entity: u32 },
    Kill { handle: Reg },
    HandleValid { handle: Reg },
    Call { fn_idx: u32, args: Vec<Reg> },
    Builtin { name: String, args: Vec<Reg> },
    DrawQ { arch: u16, args: Vec<Reg> },
    ArenaAlloc { bytes: u32 },
    ArenaFree { handle: Reg },
    ArenaLoad { handle: Reg, off: u32 },
    ArenaStore { handle: Reg, off: u32, val: Reg },
    Phi { incoming: Vec<(u32, Reg)> },
    /// Slice 2: explicit native bridge op with array/field references and
    /// scalar register arguments (array load/store, sim grid/astar, phys).
    Native { op: String, refs: Vec<u32>, args: Vec<Reg> },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Inst {
    pub dst: Reg,
    pub ty: SsaTy,
    pub kind: InstKind,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Term {
    Br(u32),
    CondBr { cond: Reg, then_bb: u32, else_bb: u32 },
    Ret(Option<Reg>),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Block {
    pub id: u32,
    pub insts: Vec<Inst>,
    pub term: Term,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Param {
    pub name: String,
    pub ty: SsaTy,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Function {
    pub name: String,
    pub params: Vec<Param>,
    pub ret: SsaTy,
    pub entry: u32,
    pub blocks: Vec<Block>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Module {
    pub version: u16,
    pub entity_count: u32,
    pub tf_types: Vec<SsaTy>,
    pub drawq_count: u32,
    pub functions: Vec<Function>,
}

impl Module {
    pub fn new() -> Module {
        Module {
            version: SSA_VERSION,
            entity_count: 0,
            tf_types: Vec::new(),
            drawq_count: 0,
            functions: Vec::new(),
        }
    }
}

// ============================================================================
// diagnostics + verify
// ============================================================================

#[derive(Debug, Clone)]
pub struct Diag {
    pub code: &'static str,
    pub func: Option<String>,
    pub block: Option<u32>,
    pub inst: Option<usize>,
    pub msg: String,
}

impl Diag {
    pub fn new(code: &'static str, msg: impl Into<String>) -> Diag {
        Diag { code, func: None, block: None, inst: None, msg: msg.into() }
    }
    fn at(mut self, func: &str, block: u32, inst: Option<usize>) -> Diag {
        self.func = Some(func.to_string());
        self.block = Some(block);
        self.inst = inst;
        self
    }
    pub fn render(&self) -> String {
        let mut loc = String::new();
        if let Some(f) = &self.func {
            loc.push_str(&format!(" in fn {}", f));
        }
        if let Some(b) = self.block {
            loc.push_str(&format!(" b{}", b));
        }
        if let Some(i) = self.inst {
            loc.push_str(&format!(" inst{}", i));
        }
        format!("{}:{} {}", self.code, loc, self.msg)
    }
}

#[derive(Debug, Clone, Default)]
pub struct VerifyReport {
    pub functions: u32,
    pub blocks: u32,
    pub insts: u32,
    pub regs: u32,
    pub phis: u32,
}

const BUILTINS: &[&str] = &[
    "sin", "cos", "abs", "min", "max", "floor", "ceil", "round", "sqrt",
    "fsqrt", "fabs", "fmin", "fmax", "lerp", "clamp", "atan2", "hypot",
    "rad", "ang", "key", "rand", "anim", "count", "plen", "pfull",
    "f32", "f64", "fsin", "fcos", "f32_sin", "f32_cos", "f64_add", "f64_sub", "f64_mul", "f64_div",
    "fixed", "int", "sector_f32", "fma",
    "sim_seed", "sim_random", "sim_rng_u32", "sim_dt", "sim_elapsed",
    "sim_now_ms", "sim_sin", "sim_cos", "sim_atan2", "sim_exp", "sim_pow",
    "phys_step",
    // Slice 15a Lua bridge builtins (single LUA_OP backend).
    "lua_table_set_num", "lua_table_set_str", "lua_table_get_num", "lua_table_get_str",
    "lua_table_len", "lua_table_count", "lua_table_key_at", "lua_table_val_at",
    "lua_print_num", "lua_print_bool", "lua_print_str", "lua_print_nl",
    "lua_math_floor", "lua_math_ceil", "lua_math_floor_div", "lua_math_floor_mod",
    "lua_math_sqrt", "lua_math_sin", "lua_math_cos", "lua_math_pow",
    "lua_math_abs", "lua_math_min", "lua_math_max",
    // Slice 15b tagged values / interned strings / type / nil checks.
    "lua_table_set_num_tag", "lua_table_set_str_tag",
    "lua_table_get_num_pay", "lua_table_get_num_tag",
    "lua_table_get_str_pay", "lua_table_get_str_tag",
    "lua_print_value", "lua_raw", "lua_to_num", "lua_truthy", "lua_check_table",
    "lua_type", "lua_str_cmp", "lua_str_len", "lua_val_eq", "lua_len", "lua_pad",
    // Slice 15c errors / pcall / xpcall / multi-result.
    "lua_pcall", "lua_xpcall", "lua_reset", "lua_ret_push",
    "lua_res_get_pay", "lua_res_get_tag", "lua_check_table_long",
    "lua_error_long", "lua_call_non_function_long",
    // Slice 15e metatables (LUA_OP selectors 48..65).
    "lua_mt_regs", "lua_mt_keys", "lua_mt_setmeta",
    "lua_mt_getmeta_tag", "lua_mt_getmeta_pay",
    "lua_mt_rawget_str_tag", "lua_mt_rawget_str_pay",
    "lua_mt_rawget_num_tag", "lua_mt_rawget_num_pay",
    "lua_mt_rawset_str", "lua_mt_rawset_num",
    "lua_mt_get_str_pay", "lua_mt_get_str_tag",
    "lua_mt_get_num_pay", "lua_mt_get_num_tag",
    "lua_mt_set_str", "lua_mt_set_num", "lua_mt_check_table",
    // Slice 15f coroutines (LUA_OP selectors 66..78).
    "lua_coro_regs", "lua_coro_keys", "lua_coro_create", "lua_coro_resume",
    "lua_coro_yield", "lua_coro_arg_pay", "lua_coro_arg_tag",
    "lua_coro_status_pay", "lua_coro_status_tag", "lua_coro_isyieldable",
    "lua_coro_close", "lua_coro_wrap_call", "lua_coro_pcall_wrap",
    // Slice D2a dynamic strings (LUA_OP selectors 79..88).
    "lua_str_concat", "lua_str_upper", "lua_str_lower", "lua_str_reverse",
    "lua_str_rep", "lua_str_sub", "lua_str_byte", "lua_str_char",
    "lua_str_format", "lua_tostring",
];

fn is_lua_dynamic_builtin(name: &str) -> bool {
    name.starts_with("lua_pad_")
        || name.starts_with("lua_check_table_pos_")
        || name.starts_with("lua_error_pos_")
        || name.starts_with("lua_call_non_function_pos_")
}

fn is_lua_void_builtin(name: &str) -> bool {
    name.starts_with("lua_print_") || name.starts_with("lua_table_set_")
        || name.starts_with("lua_pad_") || name == "lua_check_table" || name == "lua_pad"
        || name.starts_with("lua_check_table_pos_") || name == "lua_check_table_long"
        || name.starts_with("lua_error_pos_") || name == "lua_error_long"
        || name.starts_with("lua_call_non_function_pos_") || name == "lua_call_non_function_long"
        || name == "lua_reset" || name == "lua_ret_push"
        || name == "lua_mt_regs" || name == "lua_mt_keys" || name == "lua_mt_setmeta"
        || name == "lua_mt_rawset_str" || name == "lua_mt_rawset_num"
        || name == "lua_mt_set_str" || name == "lua_mt_set_num"
        || name == "lua_mt_check_table"
        || name == "lua_coro_regs" || name == "lua_coro_keys" || name == "lua_coro_yield"
}

/// Static verifier — see the module docs for the exact checks.
pub fn verify(m: &Module) -> Result<VerifyReport, Vec<Diag>> {
    let mut d: Vec<Diag> = Vec::new();
    let mut push = |diag: Diag| {
        if d.len() < 64 {
            d.push(diag);
        }
    };

    if m.version != SSA_VERSION {
        push(Diag::new(E_VERSION, format!("unsupported LILA-SSA version {} (want {})", m.version, SSA_VERSION)));
        return Err(d);
    }
    if m.functions.len() as u32 > MAX_FNS {
        push(Diag::new(E_BOUNDS, format!("function count {} exceeds max {}", m.functions.len(), MAX_FNS)));
    }
    if m.entity_count > MAX_ENTITIES {
        push(Diag::new(E_BOUNDS, format!("entity_count {} exceeds max {}", m.entity_count, MAX_ENTITIES)));
    }
    if m.tf_types.len() as u32 > MAX_TFS {
        push(Diag::new(E_BOUNDS, format!("tf count {} exceeds max {}", m.tf_types.len(), MAX_TFS)));
    }
    if m.drawq_count > MAX_DRAWQ_SLOTS {
        push(Diag::new(E_BOUNDS, format!("drawq slot count {} exceeds max {}", m.drawq_count, MAX_DRAWQ_SLOTS)));
    }
    let mut fn_names: HashMap<&str, usize> = HashMap::new();
    for (fi, f) in m.functions.iter().enumerate() {
        if fn_names.insert(f.name.as_str(), fi).is_some() {
            push(Diag::new(E_FORMAT, format!("duplicate function name '{}'", f.name)));
        }
    }

    let mut report = VerifyReport { functions: m.functions.len() as u32, ..Default::default() };

    for (fi, f) in m.functions.iter().enumerate() {
        // ---- structural checks ----
        if f.blocks.is_empty() {
            push(Diag::new(E_BLOCK, "function has no blocks").at(&f.name, 0, None));
            continue;
        }
        if f.blocks.len() as u32 > MAX_BLOCKS_PER_FN {
            push(Diag::new(E_BOUNDS, format!("block count {} exceeds max {}", f.blocks.len(), MAX_BLOCKS_PER_FN)).at(&f.name, 0, None));
        }
        let nb = f.blocks.len() as u32;
        if f.entry != 0 {
            push(Diag::new(E_BLOCK, format!("entry block {} is not canonical block 0", f.entry)).at(&f.name, 0, None));
        }
        for (bi, b) in f.blocks.iter().enumerate() {
            if b.id != bi as u32 {
                push(Diag::new(E_BLOCK, format!("block id {} is not canonical index {}", b.id, bi)).at(&f.name, b.id, None));
            }
        }
        if f.params.len() as u32 > MAX_REGS_PER_FN {
            push(Diag::new(E_STACK, format!("param count {} exceeds register bound {}", f.params.len(), MAX_REGS_PER_FN)).at(&f.name, 0, None));
        }
        {
            let mut pnames: HashMap<&str, ()> = HashMap::new();
            for (pi, p) in f.params.iter().enumerate() {
                if p.ty == SsaTy::Void {
                    push(Diag::new(E_TYPE, format!("param {} '{}' has void type", pi, p.name)).at(&f.name, 0, None));
                }
                if pnames.insert(p.name.as_str(), ()).is_some() {
                    push(Diag::new(E_FORMAT, format!("duplicate parameter '{}'", p.name)).at(&f.name, 0, None));
                }
            }
        }
        // ---- collect definitions + count registers ----
        let mut defs: HashMap<Reg, (u32, i64, SsaTy)> = HashMap::new(); // reg -> (block, inst idx; -1 = param, ty)
        for (pi, p) in f.params.iter().enumerate() {
            let r = pi as Reg;
            if r > MAX_REG_INDEX {
                push(Diag::new(E_STACK, format!("param register {} exceeds u16 bound", r)).at(&f.name, 0, None));
            }
            defs.insert(r, (0, -1, p.ty));
        }
        let mut max_reg: u32 = f.params.len().saturating_sub(1) as u32;
        let mut n_insts = 0u32;
        let mut n_phis = 0u32;
        // first pass: uniqueness of definitions
        for (bi, b) in f.blocks.iter().enumerate() {
            let mut seen_non_phi = false;
            for (ii, inst) in b.insts.iter().enumerate() {
                n_insts += 1;
                if inst.dst > max_reg { max_reg = inst.dst; }
                if inst.dst > MAX_REG_INDEX || inst.dst as u32 >= MAX_REGS_PER_FN {
                    push(Diag::new(E_STACK, format!("register {} exceeds bounded register stack {} / index {}", inst.dst, MAX_REGS_PER_FN, MAX_REG_INDEX)).at(&f.name, b.id, Some(ii)));
                }
                let is_phi = matches!(inst.kind, InstKind::Phi { .. });
                if is_phi {
                    n_phis += 1;
                    if seen_non_phi {
                        push(Diag::new(E_PHI, "Phi instruction appears after a non-Phi instruction".to_string()).at(&f.name, b.id, Some(ii)));
                    }
                } else {
                    seen_non_phi = true;
                }
                if defs.contains_key(&inst.dst) {
                    push(Diag::new(E_DUP_REG, format!("register %{} is defined more than once", inst.dst)).at(&f.name, b.id, Some(ii)));
                } else {
                    defs.insert(inst.dst, (bi as u32, ii as i64, inst.ty));
                }
            }
        }
        if (max_reg as usize + 1) > MAX_REGS_PER_FN as usize {
            push(Diag::new(E_STACK, format!("register count {} exceeds bound {}", max_reg as usize + 1, MAX_REGS_PER_FN)).at(&f.name, 0, None));
        }
        // ---- CFG, reachability, predecessors, dominators ----
        let mut succ: Vec<Vec<u32>> = vec![Vec::new(); f.blocks.len()];
        let mut preds: Vec<Vec<u32>> = vec![Vec::new(); f.blocks.len()];
        let mut bad_term = false;
        for (bi, b) in f.blocks.iter().enumerate() {
            let bi32 = bi as u32;
            match &b.term {
                Term::Br(t) => {
                    if *t >= nb {
                        push(Diag::new(E_BLOCK, format!("branch target {} does not exist", t)).at(&f.name, bi32, None));
                        bad_term = true;
                    } else {
                        succ[bi].push(*t);
                        preds[*t as usize].push(bi32);
                    }
                }
                Term::CondBr { cond, then_bb, else_bb } => {
                    let ct = defs.get(cond).map(|x| x.2);
                    match ct {
                        None => push(Diag::new(E_UNDEF, format!("condition register %{} is not defined", cond)).at(&f.name, bi32, None)),
                        Some(SsaTy::Bool) => {}
                        Some(other) => push(Diag::new(E_TYPE, format!("branch condition %{} has type {}, want bool", cond, other.name())).at(&f.name, bi32, None)),
                    }
                    for t in [*then_bb, *else_bb] {
                        if t >= nb {
                            push(Diag::new(E_BLOCK, format!("branch target {} does not exist", t)).at(&f.name, bi32, None));
                            bad_term = true;
                        } else {
                            succ[bi].push(t);
                            preds[t as usize].push(bi32);
                        }
                    }
                }
                Term::Ret(opt) => {
                    if f.ret == SsaTy::Void {
                        if let Some(r) = opt {
                            match defs.get(r) {
                                None => push(Diag::new(E_UNDEF, format!("return register %{} is not defined", r)).at(&f.name, bi32, None)),
                                Some((_, _, ty)) => push(Diag::new(E_TYPE, format!("void function returns %{} of type {}", r, ty.name())).at(&f.name, bi32, None)),
                            }
                        }
                    } else {
                        match opt {
                            None => push(Diag::new(E_TYPE, format!("non-void function (returns {}) returns no value", f.ret.name())).at(&f.name, bi32, None)),
                            Some(r) => match defs.get(r) {
                                None => push(Diag::new(E_UNDEF, format!("return register %{} is not defined", r)).at(&f.name, bi32, None)),
                                Some((_, _, ty)) => {
                                    if *ty != f.ret {
                                        push(Diag::new(E_TYPE, format!("return value %{} has type {}, want {}", r, ty.name(), f.ret.name())).at(&f.name, bi32, None));
                                    }
                                }
                            },
                        }
                    }
                }
            }
        }
        // reachability from entry block 0
        let mut reach = vec![false; f.blocks.len()];
        let mut stackv = vec![0u32];
        reach[0] = true;
        while let Some(cur) = stackv.pop() {
            for &n in &succ[cur as usize] {
                if !reach[n as usize] {
                    reach[n as usize] = true;
                    stackv.push(n);
                }
            }
        }
        for bi in 0..f.blocks.len() {
            if !reach[bi] {
                push(Diag::new(E_BLOCK, format!("block {} is unreachable from the entry", bi)).at(&f.name, bi as u32, None));
            }
        }
        // dominator sets (bitset per block)
        let words = (f.blocks.len() + 63) / 64;
        let all_ones = vec![u64::MAX; words];
        let mut dom: Vec<Vec<u64>> = vec![all_ones.clone(); f.blocks.len()];
        for bi in 0..f.blocks.len() {
            if !reach[bi] {
                dom[bi] = vec![0; words];
            }
        }
        dom[0] = vec![0; words];
        dom[0][0] |= 1;
        let mut changed = true;
        while changed {
            changed = false;
            for bi in 1..f.blocks.len() {
                if !reach[bi] { continue; }
                let mut newset = vec![u64::MAX; words];
                let mut any_pred = false;
                for &p in &preds[bi] {
                    if !reach[p as usize] { continue; }
                    any_pred = true;
                    for w in 0..words {
                        newset[w] &= dom[p as usize][w];
                    }
                }
                if !any_pred {
                    newset = vec![0; words];
                }
                newset[bi / 64] |= 1u64 << (bi % 64);
                if newset != dom[bi] {
                    dom[bi] = newset;
                    changed = true;
                }
            }
        }
        let dominates = |a: usize, b: usize| -> bool {
            if a >= f.blocks.len() || b >= f.blocks.len() { return false; }
            (dom[b][a / 64] >> (a % 64)) & 1 != 0
        };

        // helper: canonical f32 provenance
        let reg_is_canon = |reg: Reg, visiting: &mut Vec<Reg>| -> bool {
            fn rec(f: &Function, reg: Reg, visiting: &mut Vec<Reg>) -> bool {
                if visiting.contains(&reg) { return false; }
                visiting.push(reg);
                let found = f.blocks.iter().flat_map(|b| b.insts.iter()).find(|i| i.dst == reg);
                let ok = match found.map(|i| &i.kind) {
                    Some(InstKind::Const(ConstVal::F32(bits))) => *bits == canon_f32_bits(*bits),
                    Some(InstKind::CanonF32 { .. }) => true,
                    Some(InstKind::Phi { incoming }) => incoming.iter().all(|(_, r)| rec(f, *r, visiting)),
                    _ => false,
                };
                visiting.pop();
                ok
            }
            rec(f, reg, visiting)
        };

        // ---- per-instruction checks ----
        for (bi, b) in f.blocks.iter().enumerate() {
            let bi32 = bi as u32;
            // build pred id set for phi completeness
            let pred_set: Vec<u32> = {
                let mut v = preds[bi].clone();
                v.sort_unstable();
                v.dedup();
                v
            };
            for (ii, inst) in b.insts.iter().enumerate() {
                let err = |code: &'static str, msg: String| Diag::new(code, msg).at(&f.name, bi32, Some(ii));
                let ty_of = |r: Reg, push: &mut dyn FnMut(Diag)| -> Option<SsaTy> {
                    match defs.get(&r) {
                        Some((_, _, t)) => Some(*t),
                        None => {
                            push(err(E_UNDEF, format!("register %{} is not defined", r)));
                            None
                        }
                    }
                };
                let mut check_use = |r: Reg, push: &mut dyn FnMut(Diag)| {
                    match defs.get(&r) {
                        None => push(err(E_UNDEF, format!("register %{} is not defined", r))),
                        Some((db, di, _)) => {
                            let dbi = *db as usize;
                            let ok = if dbi == bi {
                                *di < ii as i64
                            } else {
                                dominates(dbi, bi)
                            };
                            if !ok {
                                push(err(E_DOMINANCE, format!("use of %{} is not dominated by its definition (b{} inst{})", r, db, di)));
                            }
                        }
                    }
                };
                // helper closures cannot both borrow `push` mutably; use local vec
                match &inst.kind {
                    InstKind::Const(cv) => {
                        if cv.ty() != inst.ty {
                            push(err(E_TYPE, format!("const of type {} defines {}", cv.ty().name(), inst.ty.name())));
                        }
                        if let ConstVal::F32(bits) = cv {
                            if *bits != canon_f32_bits(*bits) {
                                push(err(E_CANON_F32, format!("f32 literal 0x{:08X} is not the canonF32 image (want 0x{:08X})", bits, canon_f32_bits(*bits))));
                            }
                        }
                        if let ConstVal::Handle(h) = cv {
                            if handle_index(*h) >= HANDLE_SLOTS {
                                push(err(E_HANDLE_BOUNDS, format!("handle 0x{:08X} index {} is outside bounded SimArena slots {}", h, handle_index(*h), HANDLE_SLOTS)));
                            }
                            if *h == 0xFFFF_FFFF {
                                push(err(E_HANDLE_BOUNDS, "handle 0xFFFFFFFF is the invalid sentinel and cannot be a constant".to_string()));
                            }
                        }
                    }
                    InstKind::F32Bin { lhs, rhs, .. } => {
                        if inst.ty != SsaTy::F32 {
                            push(err(E_TYPE, format!("f32_bin defines {}, want f32", inst.ty.name())));
                        }
                        for (name, r) in [("lhs", lhs), ("rhs", rhs)] {
                            check_use(*r, &mut push);
                            if let Some(t) = ty_of(*r, &mut push) {
                                if t != SsaTy::F32 {
                                    push(err(E_TYPE, format!("f32_bin {} operand %{} has type {}, want f32", name, r, t.name())));
                                }
                            }
                        }
                    }
                    InstKind::F32Fma { a, b, c } => {
                        if inst.ty != SsaTy::F32 {
                            push(err(E_TYPE, format!("f32_fma (OP_FMA_F32) defines {}, want f32", inst.ty.name())));
                        }
                        for (name, r) in [("a", a), ("b", b), ("c", c)] {
                            check_use(*r, &mut push);
                            if let Some(t) = ty_of(*r, &mut push) {
                                if t != SsaTy::F32 {
                                    push(err(E_TYPE, format!("f32_fma {} operand %{} has type {}, want f32", name, r, t.name())));
                                }
                            }
                        }
                    }
                    InstKind::CanonF32 { src } => {
                        if inst.ty != SsaTy::F32 {
                            push(err(E_TYPE, format!("canon_f32 defines {}, want f32", inst.ty.name())));
                        }
                        check_use(*src, &mut push);
                        if let Some(t) = ty_of(*src, &mut push) {
                            if t != SsaTy::F32 {
                                push(err(E_TYPE, format!("canon_f32 operand %{} has type {}, want f32", src, t.name())));
                            }
                        }
                    }
                    InstKind::IntBin { lhs, rhs, .. } => {
                        if !matches!(inst.ty, SsaTy::Q32_32 | SsaTy::I32 | SsaTy::U32 | SsaTy::U64) {
                            push(err(E_TYPE, format!("int_bin defines {}, want q32_32/i32/u32/u64", inst.ty.name())));
                        }
                        for (name, r) in [("lhs", lhs), ("rhs", rhs)] {
                            check_use(*r, &mut push);
                            if let Some(t) = ty_of(*r, &mut push) {
                                if t != inst.ty {
                                    push(err(E_TYPE, format!("int_bin {} operand %{} has type {}, want {}", name, r, t.name(), inst.ty.name())));
                                }
                            }
                        }
                    }
                    InstKind::Cmp { lhs, rhs, .. } => {
                        if inst.ty != SsaTy::Bool {
                            push(err(E_TYPE, format!("cmp defines {}, want bool", inst.ty.name())));
                        }
                        check_use(*lhs, &mut push);
                        check_use(*rhs, &mut push);
                        let lt = ty_of(*lhs, &mut push);
                        let rt = ty_of(*rhs, &mut push);
                        if let (Some(a), Some(b)) = (lt, rt) {
                            if a == SsaTy::Void || b == SsaTy::Void {
                                push(err(E_TYPE, "cmp operand has void type".to_string()));
                            } else if a != b {
                                push(err(E_TYPE, format!("cmp operands have different types {} and {}", a.name(), b.name())));
                            }
                        }
                    }
                    InstKind::BoolBin { lhs, rhs, .. } => {
                        if inst.ty != SsaTy::Bool {
                            push(err(E_TYPE, format!("bool_bin defines {}, want bool", inst.ty.name())));
                        }
                        for (name, r) in [("lhs", lhs), ("rhs", rhs)] {
                            check_use(*r, &mut push);
                            if let Some(t) = ty_of(*r, &mut push) {
                                if t != SsaTy::Bool {
                                    push(err(E_TYPE, format!("bool_bin {} operand %{} has type {}, want bool", name, r, t.name())));
                                }
                            }
                        }
                    }
                    InstKind::Cast { src } => {
                        if !inst.ty.is_scalar() || inst.ty == SsaTy::Handle {
                            push(err(E_TYPE, format!("cast cannot define {}", inst.ty.name())));
                        }
                        check_use(*src, &mut push);
                        if let Some(t) = ty_of(*src, &mut push) {
                            if !t.is_scalar() || t == SsaTy::Handle || t == SsaTy::Bool {
                                push(err(E_TYPE, format!("cast operand %{} has type {}, want numeric scalar", src, t.name())));
                            }
                        }
                    }
                    InstKind::GlobalLoad { tf } => {
                        if *tf as usize >= m.tf_types.len() {
                            push(err(E_BOUNDS, format!("global_load tf {} out of range (0..{})", tf, m.tf_types.len())));
                        } else {
                            let want = m.tf_types[*tf as usize];
                            if inst.ty != want {
                                push(err(E_TYPE, format!("global_load tf {} defines {}, want {}", tf, inst.ty.name(), want.name())));
                            }
                            if want == SsaTy::Void {
                                push(err(E_TYPE, format!("global_load tf {} has void type", tf)));
                            }
                        }
                    }
                    InstKind::GlobalStore { tf, val } => {
                        if inst.ty != SsaTy::Void {
                            push(err(E_TYPE, "global_store must define void".to_string()));
                        }
                        if *tf as usize >= m.tf_types.len() {
                            push(err(E_BOUNDS, format!("global_store tf {} out of range (0..{})", tf, m.tf_types.len())));
                        } else {
                            let want = m.tf_types[*tf as usize];
                            if want == SsaTy::Void {
                                push(err(E_TYPE, format!("global_store tf {} has void type", tf)));
                            }
                            check_use(*val, &mut push);
                            if let Some(t) = ty_of(*val, &mut push) {
                                if t != want {
                                    push(err(E_TYPE, format!("global_store tf {} value %{} has type {}, want {}", tf, val, t.name(), want.name())));
                                }
                                if want == SsaTy::F32 {
                                    let mut v = Vec::new();
                                    if !reg_is_canon(*val, &mut v) {
                                        push(err(E_CANON_F32, format!("global_store of f32 %{} is not canonF32-normalized (wrap it in canon_f32)", val)));
                                    }
                                }
                            }
                        }
                    }
                    InstKind::FieldLoad { tf, handle } => {
                        if *tf as usize >= m.tf_types.len() {
                            push(err(E_BOUNDS, format!("field_load tf {} out of range (0..{})", tf, m.tf_types.len())));
                        } else {
                            let want = m.tf_types[*tf as usize];
                            if inst.ty != want {
                                push(err(E_TYPE, format!("field_load tf {} defines {}, want {}", tf, inst.ty.name(), want.name())));
                            }
                            if want == SsaTy::Void {
                                push(err(E_TYPE, format!("field_load tf {} has void type", tf)));
                            }
                        }
                        check_use(*handle, &mut push);
                        if let Some(t) = ty_of(*handle, &mut push) {
                            if t != SsaTy::Handle {
                                push(err(E_HANDLE_TYPE, format!("field_load handle %{} has type {}, want handle", handle, t.name())));
                            }
                        }
                    }
                    InstKind::FieldStore { tf, handle, val } => {
                        if inst.ty != SsaTy::Void {
                            push(err(E_TYPE, "field_store must define void".to_string()));
                        }
                        check_use(*handle, &mut push);
                        if let Some(t) = ty_of(*handle, &mut push) {
                            if t != SsaTy::Handle {
                                push(err(E_HANDLE_TYPE, format!("field_store handle %{} has type {}, want handle", handle, t.name())));
                            }
                        }
                        if *tf as usize >= m.tf_types.len() {
                            push(err(E_BOUNDS, format!("field_store tf {} out of range (0..{})", tf, m.tf_types.len())));
                        } else {
                            let want = m.tf_types[*tf as usize];
                            if want == SsaTy::Void {
                                push(err(E_TYPE, format!("field_store tf {} has void type", tf)));
                            }
                            check_use(*val, &mut push);
                            if let Some(t) = ty_of(*val, &mut push) {
                                if t != want {
                                    push(err(E_TYPE, format!("field_store tf {} value %{} has type {}, want {}", tf, val, t.name(), want.name())));
                                }
                                if want == SsaTy::F32 {
                                    let mut v = Vec::new();
                                    if !reg_is_canon(*val, &mut v) {
                                        push(err(E_CANON_F32, format!("field_store of f32 %{} is not canonF32-normalized (wrap it in canon_f32)", val)));
                                    }
                                }
                            }
                        }
                    }
                    InstKind::Spawn { entity } => {
                        if inst.ty != SsaTy::Handle {
                            push(err(E_TYPE, format!("spawn defines {}, want handle", inst.ty.name())));
                        }
                        if *entity >= m.entity_count {
                            push(err(E_HANDLE_BOUNDS, format!("spawn entity {} out of range (entity_count {})", entity, m.entity_count)));
                        }
                    }
                    InstKind::Kill { handle } => {
                        if inst.ty != SsaTy::Void {
                            push(err(E_TYPE, "kill must define void".to_string()));
                        }
                        check_use(*handle, &mut push);
                        if let Some(t) = ty_of(*handle, &mut push) {
                            if t != SsaTy::Handle {
                                push(err(E_HANDLE_TYPE, format!("kill handle %{} has type {}, want handle", handle, t.name())));
                            }
                        }
                    }
                    InstKind::HandleValid { handle } => {
                        if inst.ty != SsaTy::Bool {
                            push(err(E_TYPE, format!("handle_valid defines {}, want bool", inst.ty.name())));
                        }
                        check_use(*handle, &mut push);
                        if let Some(t) = ty_of(*handle, &mut push) {
                            if t != SsaTy::Handle {
                                push(err(E_HANDLE_TYPE, format!("handle_valid handle %{} has type {}, want handle", handle, t.name())));
                            }
                        }
                    }
                    InstKind::Call { fn_idx, args } => {
                        if *fn_idx as usize >= m.functions.len() {
                            push(err(E_BOUNDS, format!("call fn {} out of range (0..{})", fn_idx, m.functions.len())));
                        } else {
                            let callee = &m.functions[*fn_idx as usize];
                            if inst.ty != callee.ret {
                                push(err(E_TYPE, format!("call to '{}' defines {}, callee returns {}", callee.name, inst.ty.name(), callee.ret.name())));
                            }
                            if args.len() != callee.params.len() {
                                push(err(E_TYPE, format!("call to '{}' has {} args, want {}", callee.name, args.len(), callee.params.len())));
                            } else {
                                for (ai, (r, p)) in args.iter().zip(callee.params.iter()).enumerate() {
                                    check_use(*r, &mut push);
                                    if let Some(t) = ty_of(*r, &mut push) {
                                        if t != p.ty {
                                            push(err(E_TYPE, format!("call to '{}' arg {} (%{}) has type {}, want {}", callee.name, ai, r, t.name(), p.ty.name())));
                                        }
                                    }
                                }
                            }
                        }
                    }
                    InstKind::Builtin { name, args } => {
                        if !BUILTINS.contains(&name.as_str()) && !is_lua_dynamic_builtin(name) {
                            push(err(E_UNKNOWN_BUILTIN, format!("unknown builtin '{}' (not in the canonical LILA-SSA builtin set)", name)));
                        }
                        if name == "f32" || name == "f64" || name == "fixed" || name == "int" || name == "sector_f32" {
                            if args.len() != 1 {
                                push(err(E_TYPE, format!("builtin '{}' takes 1 arg, got {}", name, args.len())));
                            }
                        }
                        if name == "fma" && args.len() != 3 {
                            push(err(E_TYPE, format!("builtin 'fma' takes 3 args, got {}", args.len())));
                        }
                        let lua_void = is_lua_void_builtin(name);
                        if inst.ty == SsaTy::Void && !lua_void {
                            push(err(E_TYPE, format!("builtin '{}' must define a value", name)));
                        }
                        if inst.ty != SsaTy::Void && lua_void {
                            push(err(E_TYPE, format!("builtin '{}' must define void", name)));
                        }
                        if inst.ty == SsaTy::Handle {
                            push(err(E_HANDLE_TYPE, format!("builtin '{}' cannot define a handle", name)));
                        }
                        for r in args {
                            check_use(*r, &mut push);
                            if let Some(t) = ty_of(*r, &mut push) {
                                if t == SsaTy::Void {
                                    push(err(E_TYPE, format!("builtin '{}' operand %{} has void type", name, r)));
                                }
                            }
                        }
                    }
                    InstKind::DrawQ { arch, args } => {
                        if inst.ty != SsaTy::Void {
                            push(err(E_TYPE, "drawq must define void".to_string()));
                        }
                        if args.len() != 6 && args.len() != 9 && args.len() != 10 {
                            push(err(E_TYPE, format!("drawq expects 6, 9 or 10 args, got {}", args.len())));
                        }
                        if m.drawq_count == 0 {
                            push(err(E_BOUNDS, "drawq instruction requires a render manifest (drawq_count == 0)".to_string()));
                        }
                        for r in args {
                            check_use(*r, &mut push);
                            if let Some(t) = ty_of(*r, &mut push) {
                                if t == SsaTy::Void || t == SsaTy::Handle {
                                    push(err(E_TYPE, format!("drawq arg %{} has illegal type {}", r, t.name())));
                                }
                            }
                        }
                    }
                    InstKind::ArenaAlloc { bytes } => {
                        if inst.ty != SsaTy::Handle {
                            push(err(E_TYPE, format!("arena_alloc defines {}, want handle", inst.ty.name())));
                        }
                        if *bytes == 0 || *bytes > ARENA_MAX_ALLOC {
                            push(err(E_ARENA, format!("arena_alloc bytes {} out of bounded range 1..={}", bytes, ARENA_MAX_ALLOC)));
                        }
                    }
                    InstKind::ArenaFree { handle } => {
                        if inst.ty != SsaTy::Void {
                            push(err(E_TYPE, "arena_free must define void".to_string()));
                        }
                        check_use(*handle, &mut push);
                        if let Some(t) = ty_of(*handle, &mut push) {
                            if t != SsaTy::Handle {
                                push(err(E_HANDLE_TYPE, format!("arena_free handle %{} has type {}, want handle", handle, t.name())));
                            }
                        }
                    }
                    InstKind::ArenaLoad { handle, off } => {
                        if !inst.ty.is_scalar() || inst.ty == SsaTy::Handle {
                            push(err(E_TYPE, format!("arena_load defines {}, want scalar", inst.ty.name())));
                        }
                        let end = (*off as u64) + (inst.ty.byte_size() as u64);
                        if *off == 0xFFFF_FFFF || end > ARENA_MAX_ALLOC as u64 {
                            push(err(E_ARENA, format!("arena_load offset {} + {} bytes exceeds bounded arena span {}", off, inst.ty.byte_size(), ARENA_MAX_ALLOC)));
                        }
                        check_use(*handle, &mut push);
                        if let Some(t) = ty_of(*handle, &mut push) {
                            if t != SsaTy::Handle {
                                push(err(E_HANDLE_TYPE, format!("arena_load handle %{} has type {}, want handle", handle, t.name())));
                            }
                        }
                    }
                    InstKind::ArenaStore { handle, off, val } => {
                        if inst.ty != SsaTy::Void {
                            push(err(E_TYPE, "arena_store must define void".to_string()));
                        }
                        check_use(*handle, &mut push);
                        if let Some(t) = ty_of(*handle, &mut push) {
                            if t != SsaTy::Handle {
                                push(err(E_HANDLE_TYPE, format!("arena_store handle %{} has type {}, want handle", handle, t.name())));
                            }
                        }
                        check_use(*val, &mut push);
                        if let Some(t) = ty_of(*val, &mut push) {
                            if !t.is_scalar() || t == SsaTy::Handle {
                                push(err(E_TYPE, format!("arena_store value %{} has type {}, want scalar", val, t.name())));
                            } else {
                                let end = (*off as u64) + (t.byte_size() as u64);
                                if *off == 0xFFFF_FFFF || end > ARENA_MAX_ALLOC as u64 {
                                    push(err(E_ARENA, format!("arena_store offset {} + {} bytes exceeds bounded arena span {}", off, t.byte_size(), ARENA_MAX_ALLOC)));
                                }
                                if t == SsaTy::F32 {
                                    let mut v = Vec::new();
                                    if !reg_is_canon(*val, &mut v) {
                                        push(err(E_CANON_F32, format!("arena_store of f32 %{} is not canonF32-normalized", val)));
                                    }
                                }
                            }
                        }
                    }
                    InstKind::Native { op, refs, args } => {
                        if op.starts_with("host_") {
                            let sig = match crate::host_surface::lookup(op) {
                                Some(s) => s,
                                None => { push(err(E_UNKNOWN_BUILTIN, format!("unknown host intrinsic '{}'", op))); continue; }
                            };
                            if !refs.is_empty() || args.len() != sig.params.len() {
                                push(err(E_TYPE, format!("host intrinsic '{}' has {} refs and {} args (want 0 refs and {} args)", op, refs.len(), args.len(), sig.params.len())));
                            }
                            let want = match sig.ret {
                                crate::host_surface::HT::V => SsaTy::Void,
                                _ => SsaTy::F32,
                            };
                            if inst.ty != want {
                                push(err(E_TYPE, format!("host intrinsic '{}' defines {}, want {}", op, inst.ty.name(), want.name())));
                            }
                            continue;
                        }
                        if op.starts_with("dom_") || op == "jsrt" {
                            let (arity, arrs, rk) = match dom_sig(op) {
                                Some(x) => x,
                                None => {
                                    push(err(E_UNKNOWN_BUILTIN, format!("unknown native SSA op '{}'", op)));
                                    continue;
                                }
                            };
                            if refs.len() != 2 || args.len() != arity - arrs.len() {
                                push(err(E_TYPE, format!("native op '{}' has {} refs and {} args (wrong arity)", op, refs.len(), args.len())));
                            }
                            for rf in refs {
                                if *rf > 4096 {
                                    push(err(E_BOUNDS, format!("native op '{}' ref {} exceeds bounded table span", op, rf)));
                                }
                            }
                            let ret_ok = match rk { 1 => inst.ty == SsaTy::I32, 2 => inst.ty == SsaTy::F32, _ => inst.ty == SsaTy::Void };
                            if !ret_ok {
                                push(err(E_TYPE, format!("native op '{}' defines {}, which does not match its result type", op, inst.ty.name())));
                            }
                            continue;
                        }
                        let fixed_arity = match op.as_str() {
                            "arr_load" => Some((1usize, 1usize)),
                            "arr_store" => Some((1, 2)),
                            "spawn_field" => Some((1, 2)),
                            "sim_grid_circle" => Some((2, 4)),
                            "sim_grid_box" => Some((2, 5)),
                            "astar" => Some((2, 6)),
                            "phys_add_box" => Some((1, 7)),
                            "phys_add_sphere" => Some((0, 4)),
                            "phys_add_capsule" => Some((0, 7)),
                            "phys_hit" => Some((1, 2)),
                            "phys_ray_hit" => Some((1, 1)),
                            "phys_gravity" => Some((0, 3)),
                            "phys_set_body_vel" => Some((0, 4)),
                            "phys_get_body_pos" | "phys_get_body_vel" | "phys_get_body_ang_vel" | "phys_get_body_rot" => Some((1, 2)),
                            "phys_set_body_ang_vel" => Some((0, 4)),
                            "phys_apply_impulse" => Some((0, 7)),
                            "phys_apply_torque_impulse" => Some((0, 4)),
                            "phys_set_solver" => Some((0, 3)),
                            "phys_add_joint" => Some((0, 18)),
                            "phys_joint_read" => Some((1, 2)),
                            "phys_add_trigger" => Some((0, 6)),
                            "phys_trigger_read" => Some((1, 2)),
                            "phys_reset" => Some((0, 0)),
                            "nav_agent_init" => Some((0, 3)),
                            "nav_set_goal" => Some((0, 3)),
                            "nav_path_len" => Some((0, 1)),
                            "nav_agent_read" => Some((0, 2)),
                            "nav_load" => Some((2, 9)),
                            "nav_avoid_step" => Some((0, 0)),
                            "skel_load" => Some((2, 0)),
                            "skel_step" => Some((0, 4)),
                            "ik_two_bone" => Some((0, 7)),
                            "gltf_load" => Some((2, 0)),
                            "tile_load" => Some((1, 0)),
                            "tile_solid_at" => Some((0, 2)),
                            "tile_draw" => Some((0, 3)),
                            _ => None,
                        };
                        let arity_ok = if op == "phys_add_body" {
                            (refs.is_empty() && matches!(args.len(), 7 | 9 | 10)) || (refs.len() == 1 && args.len() == 10)
                        } else if let Some((nr, na)) = fixed_arity {
                            refs.len() == nr && args.len() == na
                        } else {
                            false
                        };
                        if fixed_arity.is_none() && op != "phys_add_body" && op != "nav_load" && op != "skel_load" && op != "gltf_load" {
                            push(err(E_UNKNOWN_BUILTIN, format!("unknown native SSA op '{}'", op)));
                        } else if !arity_ok {
                            push(err(E_TYPE, format!("native op '{}' has {} refs and {} args (wrong arity)", op, refs.len(), args.len())));
                        }
                        for rf in refs {
                            if *rf > 4096 {
                                push(err(E_BOUNDS, format!("native op '{}' ref {} exceeds bounded table span", op, rf)));
                            }
                        }
                        let ret_ok = match op.as_str() {
                            "arr_load" => inst.ty.is_scalar() && inst.ty != SsaTy::Handle,
                            "sim_grid_circle" | "sim_grid_box" | "astar" | "phys_add_body"
                            | "phys_add_joint" | "phys_joint_read" | "phys_add_trigger" | "phys_trigger_read"
                            | "nav_agent_init" | "nav_set_goal" | "nav_path_len" | "nav_load" | "nav_avoid_step"
                            | "skel_load" | "skel_step" | "ik_two_bone" | "gltf_load"
                            | "tile_load" | "tile_solid_at" | "tile_draw" => inst.ty == SsaTy::I32,
                            "nav_agent_read" => inst.ty == SsaTy::Q32_32,
                            _ => inst.ty == SsaTy::Void,
                        };
                        if !ret_ok {
                            push(err(E_TYPE, format!("native op '{}' defines {}, which does not match its result type", op, inst.ty.name())));
                        }
                        for (ai, r) in args.iter().enumerate() {
                            check_use(*r, &mut push);
                            if let Some(t) = ty_of(*r, &mut push) {
                                let want_handle = op == "spawn_field" && ai == 0;
                                let ok = if want_handle {
                                    t == SsaTy::Handle
                                } else {
                                    t.is_scalar() && t != SsaTy::Handle
                                };
                                if !ok {
                                    push(err(E_TYPE, format!("native op '{}' arg {} (%{}) has illegal type {}", op, ai, r, t.name())));
                                }
                                if matches!(inst.kind, InstKind::Native { .. }) && (op == "arr_load" || op == "arr_store") && ai == 0 {
                                    if !matches!(t, SsaTy::I32 | SsaTy::U32) {
                                        push(err(E_TYPE, format!("native op '{}' index %{} has type {}, want i32/u32", op, r, t.name())));
                                    }
                                }
                            }
                        }
                    }
                    InstKind::Phi { incoming } => {
                        // Type unification across incoming operands.
                        let mut seen_ty: Option<SsaTy> = None;
                        let mut seen_preds: Vec<u32> = Vec::new();
                        for (pred, r) in incoming {
                            if *pred >= nb {
                                push(err(E_BLOCK, format!("Phi incoming predecessor block {} does not exist", pred)));
                                continue;
                            }
                            // incoming must come from an actual predecessor edge
                            if !preds[bi].contains(pred) {
                                push(err(E_PHI, format!("Phi incoming from b{} but b{} is not a predecessor of b{}", pred, pred, bi32)));
                            }
                            if seen_preds.contains(pred) {
                                push(err(E_PHI, format!("Phi has duplicate incoming from b{}", pred)));
                            }
                            seen_preds.push(*pred);
                            match defs.get(r) {
                                None => push(err(E_UNDEF, format!("Phi incoming register %{} is not defined", r))),
                                Some((db, di, t)) => {
                                    let dbi = *db as usize;
                                    // def must dominate the incoming edge predecessor
                                    let ok = if dbi == *pred as usize {
                                        // def in the predecessor block — must be before its terminator (all insts are)
                                        true
                                    } else {
                                        dominates(dbi, *pred as usize)
                                    };
                                    if !ok {
                                        push(err(E_DOMINANCE, format!("Phi incoming %{} from b{} is not dominated by its definition (b{} inst{})", r, pred, db, di)));
                                    }
                                    match seen_ty {
                                        None => seen_ty = Some(*t),
                                        Some(st) => {
                                            if st != *t {
                                                push(err(E_TYPE, format!("Phi incoming types differ: {} vs {}", st.name(), t.name())));
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        if let Some(st) = seen_ty {
                            if st != inst.ty {
                                push(err(E_TYPE, format!("Phi defines {}, incoming type is {}", inst.ty.name(), st.name())));
                            }
                        }
                        // completeness: one incoming per CFG predecessor (zero uninitialized reads)
                        for p in &pred_set {
                            if !seen_preds.contains(p) {
                                push(err(E_UNINIT, format!("Phi is missing an incoming value for predecessor b{} (uninitialized read)", p)));
                            }
                        }
                        for p in &seen_preds {
                            if !pred_set.contains(p) {
                                // already reported above; keep silent duplicate
                            }
                        }
                    }
                }
            }
        }
        report.blocks += f.blocks.len() as u32;
        report.insts += n_insts;
        report.phis += n_phis;
        report.regs += max_reg.saturating_add(1);
        let _ = fi;
    }

    if d.is_empty() {
        Ok(report)
    } else {
        Err(d)
    }
}

/// Convenience: verify and join all diagnostics as `E_SSA_*: ...` lines.
pub fn verify_to_string(m: &Module) -> Result<VerifyReport, String> {
    verify(m).map_err(|ds| ds.iter().map(|d| d.render()).collect::<Vec<_>>().join("\n"))
}

// ============================================================================
// binary encoding / decoding
// ============================================================================

fn put_u16(b: &mut Vec<u8>, v: u16) { b.extend_from_slice(&v.to_le_bytes()); }
fn put_u32(b: &mut Vec<u8>, v: u32) { b.extend_from_slice(&v.to_le_bytes()); }
fn put_i32(b: &mut Vec<u8>, v: i32) { b.extend_from_slice(&v.to_le_bytes()); }
fn put_u64(b: &mut Vec<u8>, v: u64) { b.extend_from_slice(&v.to_le_bytes()); }
fn put_i64(b: &mut Vec<u8>, v: i64) { b.extend_from_slice(&v.to_le_bytes()); }
fn put_str(b: &mut Vec<u8>, s: &str) {
    put_u32(b, s.len() as u32);
    b.extend_from_slice(s.as_bytes());
}

struct Reader<'a> { b: &'a [u8], i: usize }

impl<'a> Reader<'a> {
    fn new(b: &'a [u8]) -> Reader<'a> { Reader { b, i: 0 } }
    fn take(&mut self, n: usize) -> Result<&'a [u8], Diag> {
        if self.i + n > self.b.len() {
            return Err(Diag::new(E_FORMAT, "unexpected end of LILA-SSA binary"));
        }
        let s = &self.b[self.i..self.i + n];
        self.i += n;
        Ok(s)
    }
    fn u8(&mut self) -> Result<u8, Diag> { Ok(self.take(1)?[0]) }
    fn u16(&mut self) -> Result<u16, Diag> {
        let s = self.take(2)?;
        Ok(u16::from_le_bytes([s[0], s[1]]))
    }
    fn u32(&mut self) -> Result<u32, Diag> {
        let s = self.take(4)?;
        Ok(u32::from_le_bytes([s[0], s[1], s[2], s[3]]))
    }
    fn i32(&mut self) -> Result<i32, Diag> { Ok(self.u32()? as i32) }
    fn u64(&mut self) -> Result<u64, Diag> {
        let s = self.take(8)?;
        let mut a = [0u8; 8];
        a.copy_from_slice(s);
        Ok(u64::from_le_bytes(a))
    }
    fn i64(&mut self) -> Result<i64, Diag> { Ok(self.u64()? as i64) }
    fn string(&mut self) -> Result<String, Diag> {
        let n = self.u32()? as usize;
        if n > 1 << 20 {
            return Err(Diag::new(E_FORMAT, "string length exceeds 1 MiB bound"));
        }
        let s = self.take(n)?;
        String::from_utf8(s.to_vec()).map_err(|_| Diag::new(E_FORMAT, "invalid UTF-8 string in LILA-SSA binary"))
    }
    fn ty(&mut self) -> Result<SsaTy, Diag> {
        let t = self.u8()?;
        SsaTy::from_tag(t).ok_or_else(|| Diag::new(E_FORMAT, format!("unknown type tag {}", t)))
    }
}

pub fn encode_binary(m: &Module) -> Vec<u8> {
    let mut b = Vec::new();
    b.extend_from_slice(&SSA_MAGIC);
    put_u16(&mut b, m.version);
    put_u32(&mut b, m.entity_count);
    put_u32(&mut b, m.tf_types.len() as u32);
    for t in &m.tf_types { b.push(t.tag()); }
    put_u32(&mut b, m.drawq_count);
    put_u32(&mut b, m.functions.len() as u32);
    for f in &m.functions {
        put_str(&mut b, &f.name);
        b.push(f.ret.tag());
        put_u32(&mut b, f.entry);
        put_u32(&mut b, f.params.len() as u32);
        for p in &f.params {
            put_str(&mut b, &p.name);
            b.push(p.ty.tag());
        }
        put_u32(&mut b, f.blocks.len() as u32);
        for bl in &f.blocks {
            put_u32(&mut b, bl.id);
            put_u32(&mut b, bl.insts.len() as u32);
            for inst in &bl.insts {
                put_u32(&mut b, inst.dst);
                b.push(inst.ty.tag());
                match &inst.kind {
                    InstKind::Const(cv) => {
                        b.push(0);
                        match cv {
                            ConstVal::F32(v) => { b.push(0); put_u32(&mut b, *v); }
                            ConstVal::F64(v) => { b.push(7); put_u64(&mut b, *v); }
                            ConstVal::Q32_32(v) => { b.push(1); put_i64(&mut b, *v); }
                            ConstVal::I32(v) => { b.push(2); put_i32(&mut b, *v); }
                            ConstVal::U32(v) => { b.push(3); put_u32(&mut b, *v); }
                            ConstVal::U64(v) => { b.push(4); put_u64(&mut b, *v); }
                            ConstVal::Bool(v) => { b.push(5); b.push(*v as u8); }
                            ConstVal::Handle(v) => { b.push(6); put_u32(&mut b, *v); }
                        }
                    }
                    InstKind::F32Bin { op, lhs, rhs } => { b.push(1); b.push(op.tag()); put_u32(&mut b, *lhs); put_u32(&mut b, *rhs); }
                    InstKind::F32Fma { a, b: bb, c } => { b.push(2); put_u32(&mut b, *a); put_u32(&mut b, *bb); put_u32(&mut b, *c); }
                    InstKind::CanonF32 { src } => { b.push(3); put_u32(&mut b, *src); }
                    InstKind::IntBin { op, lhs, rhs } => { b.push(4); b.push(op.tag()); put_u32(&mut b, *lhs); put_u32(&mut b, *rhs); }
                    InstKind::Cmp { op, lhs, rhs } => { b.push(5); b.push(op.tag()); put_u32(&mut b, *lhs); put_u32(&mut b, *rhs); }
                    InstKind::BoolBin { op, lhs, rhs } => { b.push(6); b.push(op.tag()); put_u32(&mut b, *lhs); put_u32(&mut b, *rhs); }
                    InstKind::Cast { src } => { b.push(7); put_u32(&mut b, *src); }
                    InstKind::GlobalLoad { tf } => { b.push(8); put_u32(&mut b, *tf); }
                    InstKind::GlobalStore { tf, val } => { b.push(9); put_u32(&mut b, *tf); put_u32(&mut b, *val); }
                    InstKind::FieldLoad { tf, handle } => { b.push(10); put_u32(&mut b, *tf); put_u32(&mut b, *handle); }
                    InstKind::FieldStore { tf, handle, val } => { b.push(11); put_u32(&mut b, *tf); put_u32(&mut b, *handle); put_u32(&mut b, *val); }
                    InstKind::Spawn { entity } => { b.push(12); put_u32(&mut b, *entity); }
                    InstKind::Kill { handle } => { b.push(13); put_u32(&mut b, *handle); }
                    InstKind::HandleValid { handle } => { b.push(14); put_u32(&mut b, *handle); }
                    InstKind::Call { fn_idx, args } => {
                        b.push(15); put_u32(&mut b, *fn_idx); put_u32(&mut b, args.len() as u32);
                        for a in args { put_u32(&mut b, *a); }
                    }
                    InstKind::Builtin { name, args } => {
                        b.push(16); put_str(&mut b, name); put_u32(&mut b, args.len() as u32);
                        for a in args { put_u32(&mut b, *a); }
                    }
                    InstKind::DrawQ { arch, args } => {
                        b.push(17); put_u32(&mut b, *arch as u32); put_u32(&mut b, args.len() as u32);
                        for a in args { put_u32(&mut b, *a); }
                    }
                    InstKind::ArenaAlloc { bytes } => { b.push(18); put_u32(&mut b, *bytes); }
                    InstKind::ArenaFree { handle } => { b.push(19); put_u32(&mut b, *handle); }
                    InstKind::ArenaLoad { handle, off } => { b.push(20); put_u32(&mut b, *handle); put_u32(&mut b, *off); }
                    InstKind::ArenaStore { handle, off, val } => { b.push(21); put_u32(&mut b, *handle); put_u32(&mut b, *off); put_u32(&mut b, *val); }
                    InstKind::Phi { incoming } => {
                        b.push(22); put_u32(&mut b, incoming.len() as u32);
                        for (p, r) in incoming { put_u32(&mut b, *p); put_u32(&mut b, *r); }
                    }
                    InstKind::Native { op, refs, args } => {
                        b.push(23); put_str(&mut b, op);
                        put_u32(&mut b, refs.len() as u32);
                        for rf in refs { put_u32(&mut b, *rf); }
                        put_u32(&mut b, args.len() as u32);
                        for a in args { put_u32(&mut b, *a); }
                    }
                }
            }
            match &bl.term {
                Term::Br(t) => { b.push(0); put_u32(&mut b, *t); }
                Term::CondBr { cond, then_bb, else_bb } => {
                    b.push(1); put_u32(&mut b, *cond); put_u32(&mut b, *then_bb); put_u32(&mut b, *else_bb);
                }
                Term::Ret(opt) => {
                    b.push(2);
                    match opt {
                        None => b.push(0),
                        Some(r) => { b.push(1); put_u32(&mut b, *r); }
                    }
                }
            }
        }
    }
    b
}

pub fn decode_binary(bytes: &[u8]) -> Result<Module, Diag> {
    let mut r = Reader::new(bytes);
    let magic = r.take(4).map_err(|_| Diag::new(E_FORMAT, "input is shorter than the LSSA magic"))?;
    if magic != SSA_MAGIC {
        return Err(Diag::new(E_FORMAT, "bad LILA-SSA magic (want 'LSSA')"));
    }
    let version = r.u16()?;
    if version != SSA_VERSION {
        return Err(Diag::new(E_VERSION, format!("unsupported LILA-SSA version {} (want {})", version, SSA_VERSION)));
    }
    let entity_count = r.u32()?;
    let tf_count = r.u32()?;
    if tf_count > MAX_TFS {
        return Err(Diag::new(E_BOUNDS, format!("tf count {} exceeds max {}", tf_count, MAX_TFS)));
    }
    let mut tf_types = Vec::with_capacity(tf_count as usize);
    for _ in 0..tf_count { tf_types.push(r.ty()?); }
    let drawq_count = r.u32()?;
    let fn_count = r.u32()?;
    if fn_count > MAX_FNS {
        return Err(Diag::new(E_BOUNDS, format!("function count {} exceeds max {}", fn_count, MAX_FNS)));
    }
    let mut functions = Vec::with_capacity(fn_count as usize);
    for _ in 0..fn_count {
        let name = r.string()?;
        let ret = r.ty()?;
        let entry = r.u32()?;
        let pcount = r.u32()?;
        if pcount > MAX_REGS_PER_FN {
            return Err(Diag::new(E_STACK, format!("param count {} exceeds register bound", pcount)));
        }
        let mut params = Vec::with_capacity(pcount as usize);
        for _ in 0..pcount {
            let pname = r.string()?;
            let pty = r.ty()?;
            params.push(Param { name: pname, ty: pty });
        }
        let bcount = r.u32()?;
        if bcount > MAX_BLOCKS_PER_FN {
            return Err(Diag::new(E_BOUNDS, format!("block count {} exceeds max {}", bcount, MAX_BLOCKS_PER_FN)));
        }
        let mut blocks = Vec::with_capacity(bcount as usize);
        for _ in 0..bcount {
            let id = r.u32()?;
            let icount = r.u32()?;
            if icount > 1 << 20 {
                return Err(Diag::new(E_BOUNDS, format!("instruction count {} exceeds bound", icount)));
            }
            let mut insts = Vec::with_capacity(icount as usize);
            for _ in 0..icount {
                let dst = r.u32()?;
                let ty = r.ty()?;
                let op = r.u8()?;
                let kind = match op {
                    0 => {
                        let ctag = r.u8()?;
                        let cv = match ctag {
                            0 => ConstVal::F32(r.u32()?),
                            1 => ConstVal::Q32_32(r.i64()?),
                            2 => ConstVal::I32(r.i32()?),
                            3 => ConstVal::U32(r.u32()?),
                            4 => ConstVal::U64(r.u64()?),
                            5 => ConstVal::Bool(r.u8()? != 0),
                            6 => ConstVal::Handle(r.u32()?),
                            7 => ConstVal::F64(r.u64()?),
                            _ => return Err(Diag::new(E_FORMAT, format!("unknown const tag {}", ctag))),
                        };
                        InstKind::Const(cv)
                    }
                    1 => InstKind::F32Bin { op: F32Op::from_tag(r.u8()?).ok_or_else(|| Diag::new(E_FORMAT, "unknown f32 op"))?, lhs: r.u32()?, rhs: r.u32()? },
                    2 => InstKind::F32Fma { a: r.u32()?, b: r.u32()?, c: r.u32()? },
                    3 => InstKind::CanonF32 { src: r.u32()? },
                    4 => InstKind::IntBin { op: IntOp::from_tag(r.u8()?).ok_or_else(|| Diag::new(E_FORMAT, "unknown int op"))?, lhs: r.u32()?, rhs: r.u32()? },
                    5 => InstKind::Cmp { op: CmpOp::from_tag(r.u8()?).ok_or_else(|| Diag::new(E_FORMAT, "unknown cmp op"))?, lhs: r.u32()?, rhs: r.u32()? },
                    6 => InstKind::BoolBin { op: BoolOp::from_tag(r.u8()?).ok_or_else(|| Diag::new(E_FORMAT, "unknown bool op"))?, lhs: r.u32()?, rhs: r.u32()? },
                    7 => InstKind::Cast { src: r.u32()? },
                    8 => InstKind::GlobalLoad { tf: r.u32()? },
                    9 => InstKind::GlobalStore { tf: r.u32()?, val: r.u32()? },
                    10 => InstKind::FieldLoad { tf: r.u32()?, handle: r.u32()? },
                    11 => InstKind::FieldStore { tf: r.u32()?, handle: r.u32()?, val: r.u32()? },
                    12 => InstKind::Spawn { entity: r.u32()? },
                    13 => InstKind::Kill { handle: r.u32()? },
                    14 => InstKind::HandleValid { handle: r.u32()? },
                    15 => {
                        let fn_idx = r.u32()?;
                        let n = r.u32()?;
                        if n > 4096 { return Err(Diag::new(E_FORMAT, "call arg count exceeds bound")); }
                        let mut args = Vec::with_capacity(n as usize);
                        for _ in 0..n { args.push(r.u32()?); }
                        InstKind::Call { fn_idx, args }
                    }
                    16 => {
                        let name = r.string()?;
                        let n = r.u32()?;
                        if n > 4096 { return Err(Diag::new(E_FORMAT, "builtin arg count exceeds bound")); }
                        let mut args = Vec::with_capacity(n as usize);
                        for _ in 0..n { args.push(r.u32()?); }
                        InstKind::Builtin { name, args }
                    }
                    17 => {
                        let arch = r.u32()?;
                        if arch > 0xFFFF { return Err(Diag::new(E_BOUNDS, "drawq arch exceeds u16")); }
                        let n = r.u32()?;
                        if n > 4096 { return Err(Diag::new(E_FORMAT, "drawq arg count exceeds bound")); }
                        let mut args = Vec::with_capacity(n as usize);
                        for _ in 0..n { args.push(r.u32()?); }
                        InstKind::DrawQ { arch: arch as u16, args }
                    }
                    18 => InstKind::ArenaAlloc { bytes: r.u32()? },
                    19 => InstKind::ArenaFree { handle: r.u32()? },
                    20 => InstKind::ArenaLoad { handle: r.u32()?, off: r.u32()? },
                    21 => InstKind::ArenaStore { handle: r.u32()?, off: r.u32()?, val: r.u32()? },
                    22 => {
                        let n = r.u32()?;
                        if n > 4096 { return Err(Diag::new(E_FORMAT, "phi incoming count exceeds bound")); }
                        let mut incoming = Vec::with_capacity(n as usize);
                        for _ in 0..n { incoming.push((r.u32()?, r.u32()?)); }
                        InstKind::Phi { incoming }
                    }
                    23 => {
                        let opname = r.string()?;
                        let nr = r.u32()?;
                        if nr > 4096 { return Err(Diag::new(E_FORMAT, "native ref count exceeds bound")); }
                        let mut refs = Vec::with_capacity(nr as usize);
                        for _ in 0..nr { refs.push(r.u32()?); }
                        let na = r.u32()?;
                        if na > 4096 { return Err(Diag::new(E_FORMAT, "native arg count exceeds bound")); }
                        let mut args = Vec::with_capacity(na as usize);
                        for _ in 0..na { args.push(r.u32()?); }
                        InstKind::Native { op: opname, refs, args }
                    }
                    _ => return Err(Diag::new(E_FORMAT, format!("unknown instruction opcode tag {}", op))),
                };
                insts.push(Inst { dst, ty, kind });
            }
            let tt = r.u8()?;
            let term = match tt {
                0 => Term::Br(r.u32()?),
                1 => Term::CondBr { cond: r.u32()?, then_bb: r.u32()?, else_bb: r.u32()? },
                2 => {
                    let has = r.u8()?;
                    if has > 1 { return Err(Diag::new(E_FORMAT, "bad ret has-value tag")); }
                    if has == 1 { Term::Ret(Some(r.u32()?)) } else { Term::Ret(None) }
                }
                _ => return Err(Diag::new(E_FORMAT, format!("unknown terminator tag {}", tt))),
            };
            blocks.push(Block { id, insts, term });
        }
        functions.push(Function { name, params, ret, entry, blocks });
    }
    if r.i != bytes.len() {
        return Err(Diag::new(E_FORMAT, format!("trailing bytes after LILA-SSA binary ({} left)", bytes.len() - r.i)));
    }
    Ok(Module { version, entity_count, tf_types, drawq_count, functions })
}

// ============================================================================
// JSON encoding / decoding (hand-rolled: the crate has no serde)
// ============================================================================

fn jstr(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

pub fn encode_json(m: &Module) -> String {
    let mut s = String::new();
    s.push_str(&format!(
        "{{\"format\":{},\"version\":{},\"entity_count\":{},\"tf_types\":[",
        jstr(SSA_FORMAT_NAME), m.version, m.entity_count
    ));
    for (i, t) in m.tf_types.iter().enumerate() {
        if i > 0 { s.push(','); }
        s.push_str(&jstr(t.name()));
    }
    s.push_str(&format!("],\"drawq_count\":{},\"functions\":[", m.drawq_count));
    for (fi, f) in m.functions.iter().enumerate() {
        if fi > 0 { s.push(','); }
        s.push_str(&format!("{{\"name\":{},\"ret\":{},\"entry\":{},\"params\":[", jstr(&f.name), jstr(f.ret.name()), f.entry));
        for (pi, p) in f.params.iter().enumerate() {
            if pi > 0 { s.push(','); }
            s.push_str(&format!("{{\"name\":{},\"ty\":{}}}", jstr(&p.name), jstr(p.ty.name())));
        }
        s.push_str("],\"blocks\":[");
        for (bi, b) in f.blocks.iter().enumerate() {
            if bi > 0 { s.push(','); }
            s.push_str(&format!("{{\"id\":{},\"insts\":[", b.id));
            for (ii, inst) in b.insts.iter().enumerate() {
                if ii > 0 { s.push(','); }
                s.push_str(&format!("{{\"dst\":{},\"ty\":{},", inst.dst, jstr(inst.ty.name())));
                match &inst.kind {
                    InstKind::Const(cv) => {
                        match cv {
                            ConstVal::F32(v) => s.push_str(&format!("\"op\":\"const\",\"kind\":\"f32\",\"bits\":{}", v)),
                            ConstVal::F64(v) => s.push_str(&format!("\"op\":\"const\",\"kind\":\"f64\",\"bits\":{}", v)),
                            ConstVal::Q32_32(v) => s.push_str(&format!("\"op\":\"const\",\"kind\":\"q32_32\",\"val\":{}", v)),
                            ConstVal::I32(v) => s.push_str(&format!("\"op\":\"const\",\"kind\":\"i32\",\"val\":{}", v)),
                            ConstVal::U32(v) => s.push_str(&format!("\"op\":\"const\",\"kind\":\"u32\",\"val\":{}", v)),
                            ConstVal::U64(v) => s.push_str(&format!("\"op\":\"const\",\"kind\":\"u64\",\"val\":{}", v)),
                            ConstVal::Bool(v) => s.push_str(&format!("\"op\":\"const\",\"kind\":\"bool\",\"val\":{}", if *v { "true" } else { "false" })),
                            ConstVal::Handle(v) => s.push_str(&format!("\"op\":\"const\",\"kind\":\"handle\",\"val\":{}", v)),
                        }
                    }
                    InstKind::F32Bin { op, lhs, rhs } => s.push_str(&format!("\"op\":\"f32_bin\",\"kind\":{},\"lhs\":{},\"rhs\":{}", jstr(op.name()), lhs, rhs)),
                    InstKind::F32Fma { a, b, c } => s.push_str(&format!("\"op\":\"f32_fma\",\"a\":{},\"b\":{},\"c\":{}", a, b, c)),
                    InstKind::CanonF32 { src } => s.push_str(&format!("\"op\":\"canon_f32\",\"a\":{}", src)),
                    InstKind::IntBin { op, lhs, rhs } => s.push_str(&format!("\"op\":\"int_bin\",\"kind\":{},\"lhs\":{},\"rhs\":{}", jstr(op.name()), lhs, rhs)),
                    InstKind::Cmp { op, lhs, rhs } => s.push_str(&format!("\"op\":\"cmp\",\"kind\":{},\"lhs\":{},\"rhs\":{}", jstr(op.name()), lhs, rhs)),
                    InstKind::BoolBin { op, lhs, rhs } => s.push_str(&format!("\"op\":\"bool_bin\",\"kind\":{},\"lhs\":{},\"rhs\":{}", jstr(op.name()), lhs, rhs)),
                    InstKind::Cast { src } => s.push_str(&format!("\"op\":\"cast\",\"a\":{}", src)),
                    InstKind::GlobalLoad { tf } => s.push_str(&format!("\"op\":\"global_load\",\"tf\":{}", tf)),
                    InstKind::GlobalStore { tf, val } => s.push_str(&format!("\"op\":\"global_store\",\"tf\":{},\"val\":{}", tf, val)),
                    InstKind::FieldLoad { tf, handle } => s.push_str(&format!("\"op\":\"field_load\",\"tf\":{},\"handle\":{}", tf, handle)),
                    InstKind::FieldStore { tf, handle, val } => s.push_str(&format!("\"op\":\"field_store\",\"tf\":{},\"handle\":{},\"val\":{}", tf, handle, val)),
                    InstKind::Spawn { entity } => s.push_str(&format!("\"op\":\"spawn\",\"entity\":{}", entity)),
                    InstKind::Kill { handle } => s.push_str(&format!("\"op\":\"kill\",\"handle\":{}", handle)),
                    InstKind::HandleValid { handle } => s.push_str(&format!("\"op\":\"handle_valid\",\"handle\":{}", handle)),
                    InstKind::Call { fn_idx, args } => {
                        s.push_str(&format!("\"op\":\"call\",\"fn\":{},\"args\":[", fn_idx));
                        for (j, a) in args.iter().enumerate() { if j > 0 { s.push(','); } s.push_str(&a.to_string()); }
                        s.push(']');
                    }
                    InstKind::Builtin { name, args } => {
                        s.push_str(&format!("\"op\":\"builtin\",\"name\":{},\"args\":[", jstr(name)));
                        for (j, a) in args.iter().enumerate() { if j > 0 { s.push(','); } s.push_str(&a.to_string()); }
                        s.push(']');
                    }
                    InstKind::DrawQ { arch, args } => {
                        s.push_str(&format!("\"op\":\"drawq\",\"arch\":{},\"args\":[", arch));
                        for (j, a) in args.iter().enumerate() { if j > 0 { s.push(','); } s.push_str(&a.to_string()); }
                        s.push(']');
                    }
                    InstKind::ArenaAlloc { bytes } => s.push_str(&format!("\"op\":\"arena_alloc\",\"bytes\":{}", bytes)),
                    InstKind::ArenaFree { handle } => s.push_str(&format!("\"op\":\"arena_free\",\"handle\":{}", handle)),
                    InstKind::ArenaLoad { handle, off } => s.push_str(&format!("\"op\":\"arena_load\",\"handle\":{},\"off\":{}", handle, off)),
                    InstKind::ArenaStore { handle, off, val } => s.push_str(&format!("\"op\":\"arena_store\",\"handle\":{},\"off\":{},\"val\":{}", handle, off, val)),
                    InstKind::Phi { incoming } => {
                        s.push_str("\"op\":\"phi\",\"in\":[");
                        for (j, (p, r)) in incoming.iter().enumerate() {
                            if j > 0 { s.push(','); }
                            s.push_str(&format!("[{},{}]", p, r));
                        }
                        s.push(']');
                    }
                    InstKind::Native { op, refs, args } => {
                        s.push_str(&format!("\"op\":\"native\",\"name\":{},\"refs\":[", jstr(op)));
                        for (j, rf) in refs.iter().enumerate() { if j > 0 { s.push(','); } s.push_str(&rf.to_string()); }
                        s.push_str("],\"args\":[");
                        for (j, a) in args.iter().enumerate() { if j > 0 { s.push(','); } s.push_str(&a.to_string()); }
                        s.push(']');
                    }
                }
                s.push('}');
            }
            s.push_str("],\"term\":");
            match &b.term {
                Term::Br(t) => s.push_str(&format!("{{\"op\":\"br\",\"target\":{}}}", t)),
                Term::CondBr { cond, then_bb, else_bb } => s.push_str(&format!("{{\"op\":\"cond_br\",\"cond\":{},\"then\":{},\"else\":{}}}", cond, then_bb, else_bb)),
                Term::Ret(None) => s.push_str("{\"op\":\"ret\"}"),
                Term::Ret(Some(r)) => s.push_str(&format!("{{\"op\":\"ret\",\"val\":{}}}", r)),
            }
            s.push('}');
        }
        s.push_str("]}");
    }
    s.push_str("]}");
    s
}

#[derive(Debug, Clone)]
enum JVal {
    Null,
    Bool(bool),
    Num(i128),
    Str(String),
    Arr(Vec<JVal>),
    Obj(Vec<(String, JVal)>),
}

impl JVal {
    fn get(&self, k: &str) -> Option<&JVal> {
        match self {
            JVal::Obj(es) => es.iter().find(|(n, _)| n == k).map(|(_, v)| v),
            _ => None,
        }
    }
    fn req(&self, k: &str) -> Result<&JVal, Diag> {
        self.get(k).ok_or_else(|| Diag::new(E_FORMAT, format!("JSON module missing field '{}'", k)))
    }
    fn as_arr(&self) -> Result<&[JVal], Diag> {
        match self { JVal::Arr(v) => Ok(v), _ => Err(Diag::new(E_FORMAT, "expected JSON array")) }
    }
    fn as_str(&self) -> Result<&str, Diag> {
        match self { JVal::Str(s) => Ok(s), _ => Err(Diag::new(E_FORMAT, "expected JSON string")) }
    }
    fn as_bool(&self) -> Result<bool, Diag> {
        match self { JVal::Bool(b) => Ok(*b), _ => Err(Diag::new(E_FORMAT, "expected JSON bool")) }
    }
    fn as_i128(&self) -> Result<i128, Diag> {
        match self { JVal::Num(n) => Ok(*n), _ => Err(Diag::new(E_FORMAT, "expected JSON integer")) }
    }
    fn as_u32(&self) -> Result<u32, Diag> {
        let n = self.as_i128()?;
        if n < 0 || n > u32::MAX as i128 { return Err(Diag::new(E_FORMAT, format!("JSON integer {} out of u32 range", n))); }
        Ok(n as u32)
    }
    fn as_i32(&self) -> Result<i32, Diag> {
        let n = self.as_i128()?;
        if n < i32::MIN as i128 || n > i32::MAX as i128 { return Err(Diag::new(E_FORMAT, format!("JSON integer {} out of i32 range", n))); }
        Ok(n as i32)
    }
    fn as_i64(&self) -> Result<i64, Diag> {
        let n = self.as_i128()?;
        if n < i64::MIN as i128 || n > i64::MAX as i128 { return Err(Diag::new(E_FORMAT, format!("JSON integer {} out of i64 range", n))); }
        Ok(n as i64)
    }
    fn as_u64(&self) -> Result<u64, Diag> {
        let n = self.as_i128()?;
        if n < 0 || n > u64::MAX as i128 { return Err(Diag::new(E_FORMAT, format!("JSON integer {} out of u64 range", n))); }
        Ok(n as u64)
    }
}

struct JParser<'a> { b: &'a [u8], i: usize }

impl<'a> JParser<'a> {
    fn ws(&mut self) {
        while self.i < self.b.len() && matches!(self.b[self.i], b' ' | b'\n' | b'\r' | b'\t') { self.i += 1; }
    }
    fn peek(&mut self) -> Option<u8> { self.ws(); self.b.get(self.i).copied() }
    fn value(&mut self) -> Result<JVal, Diag> {
        match self.peek().ok_or_else(|| Diag::new(E_FORMAT, "unexpected end of JSON"))? {
            b'{' => self.object(),
            b'[' => self.array(),
            b'"' => Ok(JVal::Str(self.string()?)),
            b't' => { self.lit(b"true")?; Ok(JVal::Bool(true)) }
            b'f' => { self.lit(b"false")?; Ok(JVal::Bool(false)) }
            b'n' => { self.lit(b"null")?; Ok(JVal::Null) }
            b'-' | b'0'..=b'9' => self.number(),
            c => Err(Diag::new(E_FORMAT, format!("unexpected JSON byte '{}'", c as char))),
        }
    }
    fn lit(&mut self, s: &[u8]) -> Result<(), Diag> {
        if self.i + s.len() > self.b.len() || &self.b[self.i..self.i + s.len()] != s {
            return Err(Diag::new(E_FORMAT, "invalid JSON literal"));
        }
        self.i += s.len();
        Ok(())
    }
    fn number(&mut self) -> Result<JVal, Diag> {
        let start = self.i;
        if self.b[self.i] == b'-' { self.i += 1; }
        let d0 = self.i;
        while self.i < self.b.len() && self.b[self.i].is_ascii_digit() { self.i += 1; }
        if self.i == d0 { return Err(Diag::new(E_FORMAT, "invalid JSON number")); }
        if self.i < self.b.len() && matches!(self.b[self.i], b'.' | b'e' | b'E') {
            return Err(Diag::new(E_FORMAT, "LILA-SSA JSON uses integer literals only"));
        }
        let txt = std::str::from_utf8(&self.b[start..self.i]).map_err(|_| Diag::new(E_FORMAT, "bad JSON number"))?;
        let n: i128 = txt.parse().map_err(|_| Diag::new(E_FORMAT, format!("JSON integer '{}' not representable", txt)))?;
        Ok(JVal::Num(n))
    }
    fn string(&mut self) -> Result<String, Diag> {
        if self.peek() != Some(b'"') { return Err(Diag::new(E_FORMAT, "expected JSON string")); }
        self.i += 1;
        let mut out = String::new();
        loop {
            if self.i >= self.b.len() { return Err(Diag::new(E_FORMAT, "unterminated JSON string")); }
            let c = self.b[self.i];
            self.i += 1;
            match c {
                b'"' => return Ok(out),
                b'\\' => {
                    if self.i >= self.b.len() { return Err(Diag::new(E_FORMAT, "unterminated JSON escape")); }
                    let e = self.b[self.i];
                    self.i += 1;
                    match e {
                        b'"' => out.push('"'),
                        b'\\' => out.push('\\'),
                        b'/' => out.push('/'),
                        b'n' => out.push('\n'),
                        b'r' => out.push('\r'),
                        b't' => out.push('\t'),
                        b'b' => out.push('\u{0008}'),
                        b'f' => out.push('\u{000C}'),
                        b'u' => {
                            if self.i + 4 > self.b.len() { return Err(Diag::new(E_FORMAT, "short \\u escape")); }
                            let h = std::str::from_utf8(&self.b[self.i..self.i + 4]).map_err(|_| Diag::new(E_FORMAT, "bad \\u escape"))?;
                            let cp = u32::from_str_radix(h, 16).map_err(|_| Diag::new(E_FORMAT, "bad \\u escape"))?;
                            out.push(char::from_u32(cp).unwrap_or('\u{FFFD}'));
                            self.i += 4;
                        }
                        _ => return Err(Diag::new(E_FORMAT, "unknown JSON escape")),
                    }
                }
                b if b < 0x20 => return Err(Diag::new(E_FORMAT, "control byte in JSON string")),
                _ => {
                    // copy the raw UTF-8 sequence
                    let start = self.i - 1;
                    let mut end = self.i;
                    while end < self.b.len() && (self.b[end] & 0xC0) == 0x80 { end += 1; }
                    let seg = std::str::from_utf8(&self.b[start..end]).map_err(|_| Diag::new(E_FORMAT, "invalid UTF-8 in JSON string"))?;
                    out.push_str(seg);
                    self.i = end;
                }
            }
        }
    }
    fn object(&mut self) -> Result<JVal, Diag> {
        if self.peek() != Some(b'{') { return Err(Diag::new(E_FORMAT, "expected JSON object")); }
        self.i += 1;
        let mut es = Vec::new();
        if self.peek() == Some(b'}') { self.i += 1; return Ok(JVal::Obj(es)); }
        loop {
            let k = self.string()?;
            if self.peek() != Some(b':') { return Err(Diag::new(E_FORMAT, "expected ':' in JSON object")); }
            self.i += 1;
            let v = self.value()?;
            es.push((k, v));
            match self.peek() {
                Some(b',') => { self.i += 1; }
                Some(b'}') => { self.i += 1; break; }
                _ => return Err(Diag::new(E_FORMAT, "expected ',' or '}' in JSON object")),
            }
        }
        Ok(JVal::Obj(es))
    }
    fn array(&mut self) -> Result<JVal, Diag> {
        if self.peek() != Some(b'[') { return Err(Diag::new(E_FORMAT, "expected JSON array")); }
        self.i += 1;
        let mut vs = Vec::new();
        if self.peek() == Some(b']') { self.i += 1; return Ok(JVal::Arr(vs)); }
        loop {
            let v = self.value()?;
            vs.push(v);
            match self.peek() {
                Some(b',') => { self.i += 1; }
                Some(b']') => { self.i += 1; break; }
                _ => return Err(Diag::new(E_FORMAT, "expected ',' or ']' in JSON array")),
            }
        }
        Ok(JVal::Arr(vs))
    }
}

fn jty(v: &JVal) -> Result<SsaTy, Diag> {
    let s = v.as_str()?;
    SsaTy::from_name(s).ok_or_else(|| Diag::new(E_FORMAT, format!("unknown type name '{}'", s)))
}

fn jregs(v: &JVal) -> Result<Vec<Reg>, Diag> {
    let arr = v.as_arr()?;
    if arr.len() > 4096 { return Err(Diag::new(E_FORMAT, "operand list exceeds bound")); }
    let mut out = Vec::with_capacity(arr.len());
    for x in arr { out.push(x.as_u32()?); }
    Ok(out)
}

pub fn decode_json(text: &str) -> Result<Module, Diag> {
    let mut p = JParser { b: text.as_bytes(), i: 0 };
    let root = p.value()?;
    if p.peek().is_some() {
        return Err(Diag::new(E_FORMAT, "trailing data after LILA-SSA JSON"));
    }
    if root.req("format")?.as_str()? != SSA_FORMAT_NAME {
        return Err(Diag::new(E_FORMAT, "JSON module format is not 'LILA-SSA'"));
    }
    let version = root.req("version")?.as_u32()?;
    if version != SSA_VERSION as u32 {
        return Err(Diag::new(E_VERSION, format!("unsupported LILA-SSA version {} (want {})", version, SSA_VERSION)));
    }
    let entity_count = root.req("entity_count")?.as_u32()?;
    let mut tf_types = Vec::new();
    for t in root.req("tf_types")?.as_arr()? { tf_types.push(jty(t)?); }
    let drawq_count = root.req("drawq_count")?.as_u32()?;
    let mut functions = Vec::new();
    for fj in root.req("functions")?.as_arr()? {
        let name = fj.req("name")?.as_str()?.to_string();
        let ret = jty(fj.req("ret")?)?;
        let entry = fj.req("entry")?.as_u32()?;
        let mut params = Vec::new();
        for pj in fj.req("params")?.as_arr()? {
            params.push(Param { name: pj.req("name")?.as_str()?.to_string(), ty: jty(pj.req("ty")?)? });
        }
        let mut blocks = Vec::new();
        for bj in fj.req("blocks")?.as_arr()? {
            let id = bj.req("id")?.as_u32()?;
            let mut insts = Vec::new();
            for ij in bj.req("insts")?.as_arr()? {
                let dst = ij.req("dst")?.as_u32()?;
                let ty = jty(ij.req("ty")?)?;
                let op = ij.req("op")?.as_str()?;
                let kind = match op {
                    "const" => {
                        let kind_s = ij.req("kind")?.as_str()?;
                        let cv = match kind_s {
                            "f32" => ConstVal::F32(ij.req("bits")?.as_u32()?),
                            "f64" => ConstVal::F64(ij.req("bits")?.as_u64()?),
                            "q32_32" => ConstVal::Q32_32(ij.req("val")?.as_i64()?),
                            "i32" => ConstVal::I32(ij.req("val")?.as_i32()?),
                            "u32" => ConstVal::U32(ij.req("val")?.as_u32()?),
                            "u64" => ConstVal::U64(ij.req("val")?.as_u64()?),
                            "bool" => ConstVal::Bool(ij.req("val")?.as_bool()?),
                            "handle" => ConstVal::Handle(ij.req("val")?.as_u32()?),
                            other => return Err(Diag::new(E_FORMAT, format!("unknown const kind '{}'", other))),
                        };
                        InstKind::Const(cv)
                    }
                    "f32_bin" => InstKind::F32Bin {
                        op: F32Op::from_name(ij.req("kind")?.as_str()?).ok_or_else(|| Diag::new(E_FORMAT, "unknown f32 bin kind"))?,
                        lhs: ij.req("lhs")?.as_u32()?, rhs: ij.req("rhs")?.as_u32()?,
                    },
                    "f32_fma" => InstKind::F32Fma { a: ij.req("a")?.as_u32()?, b: ij.req("b")?.as_u32()?, c: ij.req("c")?.as_u32()? },
                    "canon_f32" => InstKind::CanonF32 { src: ij.req("a")?.as_u32()? },
                    "int_bin" => InstKind::IntBin {
                        op: IntOp::from_name(ij.req("kind")?.as_str()?).ok_or_else(|| Diag::new(E_FORMAT, "unknown int bin kind"))?,
                        lhs: ij.req("lhs")?.as_u32()?, rhs: ij.req("rhs")?.as_u32()?,
                    },
                    "cmp" => InstKind::Cmp {
                        op: CmpOp::from_name(ij.req("kind")?.as_str()?).ok_or_else(|| Diag::new(E_FORMAT, "unknown cmp kind"))?,
                        lhs: ij.req("lhs")?.as_u32()?, rhs: ij.req("rhs")?.as_u32()?,
                    },
                    "bool_bin" => InstKind::BoolBin {
                        op: BoolOp::from_name(ij.req("kind")?.as_str()?).ok_or_else(|| Diag::new(E_FORMAT, "unknown bool bin kind"))?,
                        lhs: ij.req("lhs")?.as_u32()?, rhs: ij.req("rhs")?.as_u32()?,
                    },
                    "cast" => InstKind::Cast { src: ij.req("a")?.as_u32()? },
                    "global_load" => InstKind::GlobalLoad { tf: ij.req("tf")?.as_u32()? },
                    "global_store" => InstKind::GlobalStore { tf: ij.req("tf")?.as_u32()?, val: ij.req("val")?.as_u32()? },
                    "field_load" => InstKind::FieldLoad { tf: ij.req("tf")?.as_u32()?, handle: ij.req("handle")?.as_u32()? },
                    "field_store" => InstKind::FieldStore { tf: ij.req("tf")?.as_u32()?, handle: ij.req("handle")?.as_u32()?, val: ij.req("val")?.as_u32()? },
                    "spawn" => InstKind::Spawn { entity: ij.req("entity")?.as_u32()? },
                    "kill" => InstKind::Kill { handle: ij.req("handle")?.as_u32()? },
                    "handle_valid" => InstKind::HandleValid { handle: ij.req("handle")?.as_u32()? },
                    "call" => InstKind::Call { fn_idx: ij.req("fn")?.as_u32()?, args: jregs(ij.req("args")?)? },
                    "builtin" => InstKind::Builtin { name: ij.req("name")?.as_str()?.to_string(), args: jregs(ij.req("args")?)? },
                    "drawq" => {
                        let arch = ij.req("arch")?.as_u32()?;
                        if arch > 0xFFFF { return Err(Diag::new(E_BOUNDS, "drawq arch exceeds u16")); }
                        InstKind::DrawQ { arch: arch as u16, args: jregs(ij.req("args")?)? }
                    }
                    "arena_alloc" => InstKind::ArenaAlloc { bytes: ij.req("bytes")?.as_u32()? },
                    "arena_free" => InstKind::ArenaFree { handle: ij.req("handle")?.as_u32()? },
                    "arena_load" => InstKind::ArenaLoad { handle: ij.req("handle")?.as_u32()?, off: ij.req("off")?.as_u32()? },
                    "arena_store" => InstKind::ArenaStore { handle: ij.req("handle")?.as_u32()?, off: ij.req("off")?.as_u32()?, val: ij.req("val")?.as_u32()? },
                    "phi" => {
                        let mut incoming = Vec::new();
                        for pair in ij.req("in")?.as_arr()? {
                            let pa = pair.as_arr()?;
                            if pa.len() != 2 { return Err(Diag::new(E_FORMAT, "phi incoming pair must have 2 elements")); }
                            incoming.push((pa[0].as_u32()?, pa[1].as_u32()?));
                        }
                        InstKind::Phi { incoming }
                    }
                    "native" => {
                        let opname = ij.req("name")?.as_str()?.to_string();
                        let mut refs = Vec::new();
                        for x in ij.req("refs")?.as_arr()? { refs.push(x.as_u32()?); }
                        InstKind::Native { op: opname, refs, args: jregs(ij.req("args")?)? }
                    }
                    other => return Err(Diag::new(E_FORMAT, format!("unknown instruction op '{}'", other))),
                };
                insts.push(Inst { dst, ty, kind });
            }
            let tj = bj.req("term")?;
            let term = match tj.req("op")?.as_str()? {
                "br" => Term::Br(tj.req("target")?.as_u32()?),
                "cond_br" => Term::CondBr { cond: tj.req("cond")?.as_u32()?, then_bb: tj.req("then")?.as_u32()?, else_bb: tj.req("else")?.as_u32()? },
                "ret" => match tj.get("val") { Some(v) => Term::Ret(Some(v.as_u32()?)), None => Term::Ret(None) },
                other => return Err(Diag::new(E_FORMAT, format!("unknown terminator op '{}'", other))),
            };
            blocks.push(Block { id, insts, term });
        }
        functions.push(Function { name, params, ret, entry, blocks });
    }
    Ok(Module { version: version as u16, entity_count, tf_types, drawq_count, functions })
}

// ============================================================================
// mechanical lowering: ast::Program -> Module
// ============================================================================

#[derive(Clone)]
struct FnSig {
    name: String,
    params: Vec<(String, SsaTy, Option<usize>)>,
    ret: SsaTy,
}

#[derive(Clone)]
struct EntityInfo {
    name: String,
    fields: Vec<(String, u32, SsaTy)>,
    by_name: HashMap<String, (u32, SsaTy)>,
}

struct Sym {
    tf_types: Vec<SsaTy>,
    globals: HashMap<String, (u32, SsaTy)>,
    garrs: HashMap<String, (u32, SsaTy)>,
    entities: Vec<EntityInfo>,
    ent_index: HashMap<String, usize>,
    fns: Vec<FnSig>,
    fn_index: HashMap<String, usize>,
    drawq_count: u32,
}

fn ty_of_ast(t: &Ty) -> Result<SsaTy, String> {
    Ok(match t {
        Ty::Fixed => SsaTy::Q32_32,
        Ty::F32 => SsaTy::F32,
        Ty::F64 => SsaTy::F64,
        Ty::Bool => SsaTy::Bool,
        Ty::UInt(_) | Ty::SInt(_) | Ty::Ang => SsaTy::I32,
        Ty::U64 => SsaTy::U64,
        Ty::Entity(_) => SsaTy::Handle,
        other => return Err(format!("LILA-SSA lower: type {:?} has no SSA register mapping yet", other)),
    })
}

fn unify_num(a: SsaTy, b: SsaTy) -> Option<SsaTy> {
    if a == b { return Some(a); }
    if !(a.is_num() && b.is_num()) { return None; }
    if a == SsaTy::F64 || b == SsaTy::F64 { return Some(SsaTy::F64); }
    if a == SsaTy::F32 || b == SsaTy::F32 { return Some(SsaTy::F32); }
    if a == SsaTy::Q32_32 || b == SsaTy::Q32_32 { return Some(SsaTy::Q32_32); }
    if a == SsaTy::U64 || b == SsaTy::U64 { return Some(SsaTy::U64); }
    Some(SsaTy::I32)
}

fn dom_sig(name: &str) -> Option<(usize, &'static [usize], u8)> {
    Some(match name {
        "dom_create_shader" => (1, &[], 1),
        "dom_shader_source" => (2, &[], 0),
        "dom_compile_shader" => (1, &[], 0),
        "dom_create_program" => (0, &[], 1),
        "dom_attach_shader" => (2, &[], 0),
        "dom_link_program" => (1, &[], 0),
        "dom_use_program" => (1, &[], 0),
        "dom_get_attrib_location" => (2, &[], 1),
        "dom_get_uniform_location" => (2, &[], 1),
        "dom_enable_vertex_attrib_array" => (1, &[], 0),
        "dom_vertex_attrib_pointer" => (6, &[], 0),
        "dom_uniform_matrix4fv" => (3, &[2], 0),
        "dom_uniform3f" => (4, &[], 0),
        "dom_uniform4f" => (5, &[], 0),
        "dom_uniform1f" => (2, &[], 0),
        "dom_uniform1i" => (2, &[], 0),
        "dom_clear_color" => (4, &[], 0),
        "dom_clear" => (1, &[], 0),
        "dom_cap" => (2, &[], 0),
        "dom_viewport" => (4, &[], 0),
        "dom_draw_elements" => (4, &[], 0),
        "dom_draw_arrays" => (3, &[], 0),
        "dom_create_buffer" => (0, &[], 1),
        "dom_bind_buffer" => (2, &[], 0),
        "dom_buffer_data" => (3, &[1], 0),
        "dom_present" => (0, &[], 0),
        "dom_canvas_clear" => (4, &[], 0),
        "dom_canvas_set_fill" => (4, &[], 0),
        "dom_canvas_set_stroke" => (4, &[], 0),
        "dom_canvas_fill_rect" => (4, &[], 0),
        "dom_canvas_stroke_rect" => (4, &[], 0),
        "dom_canvas_fill_text" => (3, &[], 0),
        "dom_canvas_arc" => (5, &[], 0),
        "dom_canvas_round_rect" => (5, &[], 0),
        "dom_canvas_create_linear_gradient" => (4, &[], 1),
        "dom_canvas_create_radial_gradient" => (6, &[], 1),
        "dom_canvas_add_color_stop" => (6, &[], 0),
        "dom_canvas_set_fill_gradient" => (1, &[], 0),
        "dom_canvas_save" => (0, &[], 0),
        "dom_canvas_restore" => (0, &[], 0),
        "dom_canvas_translate" => (2, &[], 0),
        "dom_canvas_scale" => (2, &[], 0),
        "dom_canvas_rotate" => (1, &[], 0),
        "dom_canvas_present" => (0, &[], 0),
        "dom_audio_create_gain" => (0, &[], 1),
        "dom_audio_create_oscillator" => (0, &[], 1),
        "dom_audio_create_buffer_source" => (0, &[], 1),
        "dom_audio_set_gain" => (2, &[], 0),
        "dom_audio_set_frequency" => (2, &[], 0),
        "dom_audio_set_waveform" => (2, &[], 0),
        "dom_audio_set_buffer" => (2, &[1], 0),
        "dom_audio_connect" => (2, &[], 0),
        "dom_audio_start" => (2, &[], 0),
        "dom_audio_stop" => (2, &[], 0),
        "dom_audio_destination" => (0, &[], 1),
        "dom_audio_render" => (0, &[], 0),
        "dom_input_begin_frame" => (0, &[], 0),
        "dom_input_key_down" => (1, &[], 1),
        "dom_input_key_pressed" => (1, &[], 1),
        "dom_input_touch_active" => (0, &[], 1),
        "dom_input_touch_phase" => (0, &[], 1),
        "dom_input_touch_x" => (0, &[], 2),
        "dom_input_touch_y" => (0, &[], 2),
        "dom_input_request_animation_frame" => (0, &[], 1),
        "dom_input_now_ms" => (0, &[], 2),
        "dom_js" | "jsrt" => (6, &[], 2),
        "dom_ui_set_text" => (3, &[], 0),
        "dom_ui_text_char" => (2, &[], 0),
        "dom_ui_text_key" => (2, &[], 0),
        "dom_ui_text_shift" => (2, &[], 0),
        "dom_ui_text_len" => (1, &[], 1),
        "dom_ui_text_char_at" => (2, &[], 1),
        "dom_ui_text_caret" => (1, &[], 1),
        "dom_ui_text_sel" => (1, &[], 1),
        "dom_ui_text_submitted" => (1, &[], 1),
        "dom_ui_set_rich" => (2, &[], 0),
        "dom_ui_set_select" => (3, &[], 0),
        "dom_ui_set_slider" => (3, &[], 0),
        "dom_ui_set_tabs" => (3, &[], 0),
        "dom_ui_set_scroll" => (3, &[], 0),
        "dom_ui_scroll_to" => (2, &[], 0),
        "dom_ui_scroll_by" => (2, &[], 0),
        "dom_ui_pointer" => (3, &[], 0),
        "dom_ui_wheel" => (1, &[], 0),
        "dom_ui_nav" => (1, &[], 0),
        "dom_ui_nav_stick" => (2, &[], 0),
        "dom_ui_accept" => (0, &[], 0),
        "dom_ui_tab_step" => (2, &[], 0),
        "dom_ui_focus_set" => (1, &[], 0),
        "dom_ui_draw" => (0, &[], 0),
        "dom_ui_focus" => (0, &[], 1),
        "dom_ui_rect" => (2, &[], 2),
        "dom_ui_scroll_of" => (1, &[], 2),
        "dom_ui_scroll_max" => (1, &[], 2),
        "dom_ui_slider_value" => (1, &[], 2),
        "dom_ui_select_index" => (1, &[], 1),
        "dom_ui_select_open" => (1, &[], 1),
        "dom_ui_tab_index" => (1, &[], 1),
        "dom_ui_tree_index" => (1, &[], 1),
        "dom_ui_tree_step" => (2, &[], 1),
        "dom_ui_set_tree" => (3, &[], 0),
        "dom_ui_tree_changed" => (1, &[], 1),
        "dom_ui_editor_dirty" => (0, &[], 1),
        "dom_ui_editor_set_dirty" => (1, &[], 0),
        "dom_ui_parse_fixed" => (2, &[], 2),
        "dom_ui_parse_int" => (2, &[], 1),
        "dom_ui_copy_str" => (2, &[], 0),
        "dom_ui_append_str" => (2, &[], 0),
        "dom_ui_append_int" => (2, &[], 0),
        "dom_ui_append_fixed" => (2, &[], 0),
        "dom_ui_export_begin" => (0, &[], 0),
        "dom_ui_export_str" => (1, &[], 0),
        "dom_ui_export_int" => (1, &[], 0),
        "dom_ui_export_fixed" => (1, &[], 0),
        "dom_ui_editor_save_done" => (0, &[], 0),
        "dom_ui_editor_save_seq" => (0, &[], 1),
        "dom_ui_editor_export_len" => (0, &[], 1),
        "dom_ui_export_nl" => (0, &[], 0),
        "dom_ui_str_eq" => (2, &[], 1),
        "dom_ui_str_append_char" => (2, &[], 0),
        "dom_ui_export_hex2" => (1, &[], 0),
        "dom_ui_str_append_hex2" => (2, &[], 0),
        "dom_ui_gizmo_set_node" => (4, &[], 0),
        "dom_ui_gizmo_pos_x" => (0, &[], 2),
        "dom_ui_gizmo_pos_y" => (0, &[], 2),
        "dom_ui_gizmo_pos_z" => (0, &[], 2),
        "dom_ui_gizmo_active" => (0, &[], 1),
        "dom_ui_gizmo_released" => (0, &[], 1),
        "dom_ui_gizmo_finish" => (0, &[], 1),
        "dom_ui_gizmo_set_snap" => (1, &[], 0),
        "dom_ui_undo_begin" => (3, &[], 0),
        "dom_ui_undo_before" => (2, &[], 0),
        "dom_ui_undo_after" => (2, &[], 0),
        "dom_ui_undo_name_before" => (1, &[], 0),
        "dom_ui_undo_name_after" => (1, &[], 0),
        "dom_ui_undo_commit" => (0, &[], 0),
        "dom_ui_undo_pop" => (0, &[], 1),
        "dom_ui_redo_pop" => (0, &[], 1),
        "dom_ui_applied_node" => (0, &[], 1),
        "dom_ui_applied_field" => (0, &[], 1),
        "dom_ui_applied_fixed" => (1, &[], 2),
        "dom_ui_applied_int" => (1, &[], 1),
        "dom_ui_applied_copy_name" => (1, &[], 0),
        "dom_ui_applied_clear" => (0, &[], 0),
        "dom_ui_tt_toggle_pause" => (0, &[], 1),
        "dom_ui_tt_step" => (0, &[], 0),
        "dom_ui_tt_scrub" => (1, &[], 0),
        "dom_ui_tt_overlay" => (1, &[], 1),
        "dom_ui_tt_overlay_on" => (0, &[], 1),
        "dom_ui_tt_read_only" => (0, &[], 1),
        "dom_ui_tt_live_frame" => (0, &[], 1),
        "dom_ui_tt_view_frame" => (0, &[], 1),
        "dom_ui_tt_depth" => (0, &[], 1),
        "dom_ui_tt_paused" => (0, &[], 1),
        "dom_ui_fsm_set_counts" => (2, &[], 0),
        "dom_ui_fsm_set_node" => (3, &[], 0),
        "dom_ui_fsm_set_edge" => (3, &[], 0),
        "dom_ui_fsm_set_current" => (1, &[], 0),
        "dom_ui_fsm_sel_kind" => (0, &[], 1),
        "dom_ui_fsm_sel_index" => (0, &[], 1),
        "dom_ui_fsm_dirty" => (0, &[], 1),
        "dom_ui_fsm_clear_dirty" => (0, &[], 0),
        "dom_ui_fsm_pan" => (2, &[], 0),
        "dom_ui_fsm_set_dirty" => (1, &[], 0),
        "dom_ui_fsm_sel_changed" => (0, &[], 1),
        "dom_ui_anim_set_info" => (3, &[], 0),
        "dom_ui_anim_set_track" => (3, &[], 0),
        "dom_ui_anim_set_kf" => (3, &[], 0),
        "dom_ui_anim_set_playhead" => (1, &[], 0),
        "dom_ui_anim_sel_kind" => (0, &[], 1),
        "dom_ui_anim_sel_index" => (0, &[], 1),
        "dom_ui_anim_sel_changed" => (0, &[], 1),
        "dom_ui_anim_dirty" => (0, &[], 1),
        "dom_ui_anim_clear_dirty" => (0, &[], 0),
        "dom_ui_anim_drag_active" => (0, &[], 1),
        "dom_ui_anim_drag_index" => (0, &[], 1),
        "dom_ui_anim_drag_tick" => (0, &[], 1),
        "dom_ui_anim_drag_finished" => (0, &[], 1),
        "dom_ui_anim_kf_tick" => (1, &[], 1),
        "dom_ui_anim_kf_value" => (1, &[], 2),
        "dom_ui_anim_kf_count" => (0, &[], 1),
        "dom_ui_anim_playhead" => (0, &[], 1),
        _ => return None,
    })
}

fn builtin_ret_ty(name: &str, args: &[SsaTy]) -> Result<SsaTy, String> {
    Ok(match name {
        "f32" | "sector_f32" => SsaTy::F32,
        "f64" | "fsin" | "fcos" | "f64_add" | "f64_sub" | "f64_mul" | "f64_div" => SsaTy::F64,
        "f32_sin" | "f32_cos" => SsaTy::F32,
        "fixed" => SsaTy::Q32_32,
        "int" => SsaTy::I32,
        "key" | "pfull" => SsaTy::Bool,
        "rand" | "count" | "plen" | "ang" => SsaTy::I32,
        "anim" => SsaTy::Q32_32,
        "sin" | "cos" | "abs" | "min" | "max" | "floor" | "ceil" | "round" | "sqrt"
        | "fsqrt" | "fabs" | "fmin" | "fmax" | "lerp" | "clamp" | "atan2" | "hypot" | "rad" | "fma" => {
            if args.iter().any(|t| *t == SsaTy::F64) { SsaTy::F64 }
            else if args.iter().any(|t| *t == SsaTy::F32) { SsaTy::F32 } else { SsaTy::Q32_32 }
        }
        "sim_seed" | "sim_rng_u32" | "phys_step" => SsaTy::I32,
        "sim_random" | "sim_dt" | "sim_elapsed" | "sim_now_ms" | "sim_sin" | "sim_cos"
        | "sim_atan2" | "sim_exp" | "sim_pow" => SsaTy::F32,
        "lua_pad" => SsaTy::Void,
        other => return Err(format!("LILA-SSA lower: unknown builtin '{}'", other)),
    })
}

const BUILTIN_NAMES: &[&str] = &[
    "sin", "cos", "abs", "min", "max", "floor", "ceil", "round", "sqrt",
    "fsqrt", "fabs", "fmin", "fmax", "lerp", "clamp", "atan2", "hypot",
    "rad", "ang", "key", "rand", "anim", "count", "plen", "pfull",
    "f32", "f64", "fsin", "fcos", "f32_sin", "f32_cos", "f64_add", "f64_sub", "f64_mul", "f64_div",
    "fixed", "int", "sector_f32", "fma",
    "sim_seed", "sim_random", "sim_rng_u32", "sim_dt", "sim_elapsed",
    "sim_now_ms", "sim_sin", "sim_cos", "sim_atan2", "sim_exp", "sim_pow",
    "phys_step",
    "nav_load", "nav_agent_init", "nav_set_goal", "nav_path_len", "nav_agent_read", "nav_avoid_step",
    "skel_load", "skel_step", "ik_two_bone", "gltf_load",
    "tile_load", "tile_solid_at", "tile_draw", "lua_pad",
];

fn array_ref(sym: &Sym, e: &Expr) -> Result<(u32, SsaTy), String> {
    match e {
        Expr::Ident(n) => sym.garrs.get(n).copied().ok_or_else(|| format!("LILA-SSA lower: '{}' is not a global array", n)),
        _ => Err("LILA-SSA lower: expected a global array name".to_string()),
    }
}

fn special_spawn_field(name: &str) -> Option<u32> {
    match name {
        "size_w" => Some(0),
        "size_h" => Some(1),
        "move_and_slide" => Some(2),
        "solid" => Some(3),
        _ => None,
    }
}

fn expr_ty(
    sym: &Sym,
    e: &Expr,
    locals: &HashMap<String, (SsaTy, Option<usize>)>,
) -> Result<SsaTy, String> {
    Ok(match e {
        Expr::IntLit(v) => {
            if *v <= i32::MAX as u32 { SsaTy::I32 } else { SsaTy::U32 }
        }
        Expr::FixLit(_) => SsaTy::Q32_32,
        Expr::F32Lit(_) => SsaTy::F32,
        Expr::F64Lit(_) => SsaTy::F64,
        Expr::BoolLit(_) => SsaTy::Bool,
        Expr::Atom(_) => SsaTy::I32,
        Expr::U64Lit(_) => SsaTy::U64,
        Expr::Ident(n) => {
            if let Some((t, _)) = locals.get(n) {
                *t
            } else if let Some((_, t)) = sym.globals.get(n) {
                *t
            } else {
                return Err(format!("LILA-SSA lower: unknown identifier '{}'", n));
            }
        }
        Expr::Field(base, name) => {
            let ent = match &**base {
                Expr::Ident(n) => locals.get(n).and_then(|(_, en)| *en),
                _ => None,
            };
            let ei = ent.ok_or_else(|| format!("LILA-SSA lower: field '{}' is only supported on an entity parameter/local", name))?;
            sym.entities[ei]
                .by_name
                .get(name)
                .map(|(_, t)| *t)
                .ok_or_else(|| format!("LILA-SSA lower: entity '{}' has no field '{}'", sym.entities[ei].name, name))?
        }
        Expr::Unary(op, inner) => {
            let t = expr_ty(sym, inner, locals)?;
            match op {
                ast::UnOp::Not => SsaTy::Bool,
                ast::UnOp::Neg => t,
            }
        }
        Expr::Binary(op, lhs, rhs) => match op {
            BinOp::LAnd | BinOp::LOr => SsaTy::Bool,
            BinOp::Eq | BinOp::Ne | BinOp::Lt | BinOp::Gt | BinOp::Le | BinOp::Ge => SsaTy::Bool,
            _ => {
                let lt = expr_ty(sym, lhs, locals)?;
                let rt = expr_ty(sym, rhs, locals)?;
                unify_num(lt, rt).ok_or_else(|| format!("LILA-SSA lower: cannot unify operator operand types {} and {}", lt.name(), rt.name()))?
            }
        },
        Expr::Ternary(_, a, b) => {
            let ta = expr_ty(sym, a, locals)?;
            let tb = expr_ty(sym, b, locals)?;
            if ta == tb { ta } else {
                unify_num(ta, tb).ok_or_else(|| format!("LILA-SSA lower: ternary arms {} and {} do not unify", ta.name(), tb.name()))?
            }
        }
        Expr::Index(base, idx) => {
            let (_, et) = array_ref(sym, base)?;
            let it = expr_ty(sym, idx, locals)?;
            if !matches!(it, SsaTy::I32 | SsaTy::U32) {
                return Err(format!("LILA-SSA lower: array index has type {}, want int", it.name()));
            }
            et
        }
        Expr::Call(name, args) => {
            match name.as_str() {
                "astar" => {
                    if args.len() != 8 { return Err("LILA-SSA lower: astar takes 8 args".to_string()); }
                    array_ref(sym, &args[0])?; array_ref(sym, &args[3])?;
                    for i in [1usize, 2, 4, 5, 6, 7] { let _ = expr_ty(sym, &args[i], locals)?; }
                    return Ok(SsaTy::I32);
                }
                "sim_grid_circle" => {
                    if args.len() != 6 { return Err("LILA-SSA lower: sim_grid_circle takes 6 args".to_string()); }
                    array_ref(sym, &args[0])?; array_ref(sym, &args[5])?;
                    for i in 1..5 { let _ = expr_ty(sym, &args[i], locals)?; }
                    return Ok(SsaTy::I32);
                }
                "sim_grid_box" => {
                    if args.len() != 7 { return Err("LILA-SSA lower: sim_grid_box takes 7 args".to_string()); }
                    array_ref(sym, &args[0])?; array_ref(sym, &args[6])?;
                    for i in 1..6 { let _ = expr_ty(sym, &args[i], locals)?; }
                    return Ok(SsaTy::I32);
                }
                "phys_add_body" => {
                    let skip = if args.len() == 11 { array_ref(sym, &args[6])?; Some(6usize) } else { None };
                    if !matches!(args.len(), 7 | 9 | 10 | 11) {
                        return Err(format!("LILA-SSA lower: phys_add_body takes 7, 9, 10 or 11 args, got {}", args.len()));
                    }
                    for (i, a) in args.iter().enumerate() {
                        if Some(i) == skip { continue; }
                        let _ = expr_ty(sym, a, locals)?;
                    }
                    return Ok(SsaTy::I32);
                }
                "nav_load" => {
                    if args.len() != 11 { return Err("LILA-SSA lower: nav_load takes 11 args".to_string()); }
                    array_ref(sym, &args[9])?;
                    array_ref(sym, &args[10])?;
                    for i in 0..9 { let _ = expr_ty(sym, &args[i], locals)?; }
                    return Ok(SsaTy::I32);
                }
                "nav_agent_init" | "nav_set_goal" => {
                    if args.len() != 3 { return Err(format!("LILA-SSA lower: {} takes 3 args", name)); }
                    for a in args { let _ = expr_ty(sym, a, locals)?; }
                    return Ok(SsaTy::I32);
                }
                "nav_path_len" => {
                    if args.len() != 1 { return Err("LILA-SSA lower: nav_path_len takes 1 arg".to_string()); }
                    let _ = expr_ty(sym, &args[0], locals)?;
                    return Ok(SsaTy::I32);
                }
                "nav_agent_read" => {
                    if args.len() != 2 { return Err("LILA-SSA lower: nav_agent_read takes 2 args".to_string()); }
                    let _ = expr_ty(sym, &args[0], locals)?;
                    let _ = expr_ty(sym, &args[1], locals)?;
                    return Ok(SsaTy::Q32_32);
                }
                "nav_avoid_step" => {
                    if !args.is_empty() { return Err("LILA-SSA lower: nav_avoid_step takes 0 args".to_string()); }
                    return Ok(SsaTy::I32);
                }
                "skel_load" => {
                    if args.len() != 2 { return Err("LILA-SSA lower: skel_load takes 2 args".to_string()); }
                    array_ref(sym, &args[0])?;
                    array_ref(sym, &args[1])?;
                    return Ok(SsaTy::I32);
                }
                "skel_step" => {
                    if args.len() != 4 { return Err("LILA-SSA lower: skel_step takes 4 args".to_string()); }
                    for a in args { let _ = expr_ty(sym, a, locals)?; }
                    return Ok(SsaTy::I32);
                }
                "ik_two_bone" => {
                    if args.len() != 7 { return Err("LILA-SSA lower: ik_two_bone takes 7 args".to_string()); }
                    for a in args { let _ = expr_ty(sym, a, locals)?; }
                    return Ok(SsaTy::I32);
                }
                "gltf_load" => {
                    if args.len() != 2 { return Err("LILA-SSA lower: gltf_load takes 2 args".to_string()); }
                    array_ref(sym, &args[0])?;
                    array_ref(sym, &args[1])?;
                    return Ok(SsaTy::I32);
                }
                "tile_load" => {
                    if args.len() != 1 { return Err("LILA-SSA lower: tile_load takes 1 arg".to_string()); }
                    array_ref(sym, &args[0])?;
                    return Ok(SsaTy::I32);
                }
                "tile_solid_at" => {
                    if args.len() != 2 { return Err("LILA-SSA lower: tile_solid_at takes 2 args".to_string()); }
                    for a in args { let _ = expr_ty(sym, a, locals)?; }
                    return Ok(SsaTy::I32);
                }
                "tile_draw" => {
                    if args.len() != 3 { return Err("LILA-SSA lower: tile_draw takes 3 args".to_string()); }
                    for a in args { let _ = expr_ty(sym, a, locals)?; }
                    return Ok(SsaTy::I32);
                }
                _ => {}
            }
            if name.starts_with("host_") {
                let sig = crate::host_surface::lookup(name).ok_or_else(|| format!("LILA-SSA lower: unknown host intrinsic '{}'", name))?;
                if args.len() != sig.params.len() { return Err(format!("LILA-SSA lower: {} takes {} args", name, sig.params.len())); }
                for a in args.iter() { let _ = expr_ty(sym, a, locals)?; }
                return Ok(match sig.ret { crate::host_surface::HT::V => SsaTy::Void, _ => SsaTy::F32 });
            }
            if name.starts_with("dom_") || name == "jsrt" {
                let (arity, arrs, rk) = dom_sig(name).ok_or_else(|| format!("LILA-SSA lower: unknown DOM op '{}'", name))?;
                if args.len() != arity { return Err(format!("LILA-SSA lower: {} takes {} args", name, arity)); }
                for (i, a) in args.iter().enumerate() {
                    if arrs.contains(&i) { array_ref(sym, a)?; } else { let _ = expr_ty(sym, a, locals)?; }
                }
                return Ok(match rk { 1 => SsaTy::I32, 2 => SsaTy::F32, _ => SsaTy::Void });
            }
            let ats: Result<Vec<SsaTy>, String> = args.iter().map(|a| expr_ty(sym, a, locals)).collect();
            let ats = ats?;
            if fn_index_has(sym, name) {
                return Ok(sym.fns[*sym.fn_index.get(name).unwrap()].ret);
            }
            if !BUILTIN_NAMES.contains(&name.as_str()) {
                return Err(format!("LILA-SSA lower: unknown function/builtin '{}'", name));
            }
            builtin_ret_ty(name, &ats)?
        }
        Expr::Spawn(tyname, _) => {
            if !sym.ent_index.contains_key(tyname) {
                return Err(format!("LILA-SSA lower: spawn of unknown entity '{}'", tyname));
            }
            SsaTy::Handle
        }
        other => return Err(format!("LILA-SSA lower: expression {:?} has no SSA mapping yet", other)),
    })
}

fn fn_index_has(sym: &Sym, name: &str) -> bool {
    sym.fn_index.contains_key(name)
}

/// Slice 3: collect `let` bindings from a body (iterating to a fixpoint so a
/// let may mention an earlier let). The return-type inference pass needs the
/// local table to type `return local;`; previously only params existed there.
fn collect_let_tys(
    sym: &Sym,
    stmts: &[Stmt],
    locals: &mut HashMap<String, (SsaTy, Option<usize>)>,
) {
    for s in stmts {
        match s {
            Stmt::At { inner, .. } => collect_let_tys(sym, std::slice::from_ref(&**inner), locals),
            Stmt::Let(name, e) => {
                if !locals.contains_key(name) {
                    if let Ok(t) = expr_ty(sym, e, locals) {
                        locals.insert(name.clone(), (t, None));
                    }
                }
            }
            Stmt::If(_, a, b) => { collect_let_tys(sym, a, locals); collect_let_tys(sym, b, locals); }
            Stmt::While(_, b) | Stmt::For(_, _, b) | Stmt::ForNum(_, _, _, b) => collect_let_tys(sym, b, locals),
            Stmt::Switch(_, arms, dflt) => {
                for (_, b) in arms { collect_let_tys(sym, b, locals); }
                if let Some(d) = dflt { collect_let_tys(sym, d, locals); }
            }
            _ => {}
        }
    }
}

fn collect_return_tys(
    sym: &Sym,
    stmts: &[Stmt],
    locals: &HashMap<String, (SsaTy, Option<usize>)>,
    out: &mut Vec<SsaTy>,
) -> Result<(), String> {
    for s in stmts {
        match s {
            Stmt::At { inner, .. } => collect_return_tys(sym, std::slice::from_ref(&**inner), locals, out)?,
            Stmt::Return(Some(e)) => out.push(expr_ty(sym, e, locals)?),
            Stmt::Return(None) => {}
            Stmt::If(_, a, b) => {
                collect_return_tys(sym, a, locals, out)?;
                collect_return_tys(sym, b, locals, out)?;
            }
            Stmt::While(_, b) | Stmt::For(_, _, b) | Stmt::ForNum(_, _, _, b) => {
                collect_return_tys(sym, b, locals, out)?;
            }
            Stmt::Switch(_, arms, dflt) => {
                for (_, b) in arms { collect_return_tys(sym, b, locals, out)?; }
                if let Some(d) = dflt { collect_return_tys(sym, d, locals, out)?; }
            }
            _ => {}
        }
    }
    Ok(())
}

pub fn lower_program(prog: &ast::Program, _atom_names: &[String]) -> Result<Module, String> {
    let mut sym = Sym {
        tf_types: Vec::new(),
        globals: HashMap::new(),
        garrs: HashMap::new(),
        entities: Vec::new(),
        ent_index: HashMap::new(),
        fns: Vec::new(),
        fn_index: HashMap::new(),
        drawq_count: prog.renders.first().map(|r| r.prims.len() as u32).unwrap_or(0),
    };
    // Globals come first in the typed-field table.
    for g in &prog.globals {
        let ty = ty_of_ast(&g.ty)?;
        let tf = sym.tf_types.len() as u32;
        sym.tf_types.push(ty);
        sym.globals.insert(g.name.clone(), (tf, ty));
    }
    for (ai, a) in prog.garrs.iter().enumerate() {
        let et = ty_of_ast(&a.elem)?;
        sym.garrs.insert(a.name.clone(), (ai as u32, et));
    }
    // Entities + their fields.
    for (ei, e) in prog.entities.iter().enumerate() {
        sym.ent_index.insert(e.name.clone(), ei);
        let mut fields = Vec::new();
        let mut by_name = HashMap::new();
        for f in &e.fields {
            let ty = ty_of_ast(&f.ty)?;
            let tf = sym.tf_types.len() as u32;
            sym.tf_types.push(ty);
            fields.push((f.name.clone(), tf, ty));
            by_name.insert(f.name.clone(), (tf, ty));
        }
        sym.entities.push(EntityInfo { name: e.name.clone(), fields, by_name });
    }
    // Function signatures (params from the declaration, return types inferred).
    // LILA overloads system fns by entity parameter (`update()` and
    // `update(e: Dot)`): every SSA function gets a canonical unique name.
    let mut name_counts: HashMap<String, u32> = HashMap::new();
    let mut fn_canon_names: Vec<String> = Vec::new();
    for f in &prog.fns {
        let mut params = Vec::new();
        for (pn, pt) in &f.params {
            let ty = ty_of_ast(pt)?;
            let ent = match pt {
                Ty::Entity(en) => Some(*sym.ent_index.get(en).ok_or_else(|| format!("LILA-SSA lower: fn {} param '{}' names unknown entity '{}'", f.name, pn, en))?),
                _ => None,
            };
            params.push((pn.clone(), ty, ent));
        }
        let n = name_counts.entry(f.name.clone()).or_insert(0);
        let cname = if *n == 0 { f.name.clone() } else { format!("{}${}", f.name, n) };
        *n += 1;
        fn_canon_names.push(cname.clone());
        sym.fn_index.entry(f.name.clone()).or_insert(sym.fns.len());
        sym.fns.push(FnSig { name: cname, params, ret: SsaTy::Void });
    }
    for _round in 0..16 {
        let mut changed = false;
        for (fi, f) in prog.fns.iter().enumerate() {
            let mut locals: HashMap<String, (SsaTy, Option<usize>)> = HashMap::new();
            for (pn, t, en) in &sym.fns[fi].params {
                locals.insert(pn.clone(), (*t, *en));
            }
            for _ in 0..8 {
                let before = locals.len();
                collect_let_tys(&sym, &f.body, &mut locals);
                if locals.len() == before { break; }
            }
            let mut rts = Vec::new();
            collect_return_tys(&sym, &f.body, &locals, &mut rts)
                .map_err(|e| format!("{} (return type of fn '{}')", e, f.name))?;
            for rt in rts {
                let cur = sym.fns[fi].ret;
                if cur == SsaTy::Void {
                    sym.fns[fi].ret = rt;
                    changed = true;
                } else if cur != rt {
                    let u = unify_num(cur, rt).ok_or_else(|| format!(
                        "LILA-SSA lower: fn '{}' returns conflicting types {} and {}", f.name, cur.name(), rt.name()))?;
                    if u != cur {
                        sym.fns[fi].ret = u;
                        changed = true;
                    }
                }
            }
        }
        if !changed { break; }
    }

    let mut module = Module {
        version: SSA_VERSION,
        entity_count: prog.entities.len() as u32,
        tf_types: sym.tf_types.clone(),
        drawq_count: sym.drawq_count,
        functions: Vec::new(),
    };
    for (fi, f) in prog.fns.iter().enumerate() {
        let sig = sym.fns[fi].clone();
        let mut builder = Builder::new(sig.params.len() as u32);
        let lo = Lower { sym: &sym, ret: sig.ret };
        let mut env = Env::default();
        for (pi, (pn, ty, en)) in sig.params.iter().enumerate() {
            env.vars.insert(pn.clone(), Var { reg: pi as u32, ty: *ty, entity: *en });
        }
        let falls = lo.stmts(&mut builder, &mut env, &f.body)
            .map_err(|e| format!("{} (in fn '{}')", e, f.name))?;
        if falls {
            if sig.ret == SsaTy::Void {
                builder.term(Term::Ret(None))?;
            } else {
                let z = zero_const(sig.ret)?;
                let r = builder.emit(sig.ret, InstKind::Const(z))?;
                builder.term(Term::Ret(Some(r)))?;
            }
        }
        let blocks = builder.finish()?;
        module.functions.push(Function {
            name: fn_canon_names[fi].clone(),
            params: sig.params.iter().map(|(n, t, _)| Param { name: n.clone(), ty: *t }).collect(),
            ret: sig.ret,
            entry: 0,
            blocks,
        });
    }
    Ok(module)
}

fn zero_const(ty: SsaTy) -> Result<ConstVal, String> {
    Ok(match ty {
        SsaTy::F32 => ConstVal::F32(0),
        SsaTy::F64 => ConstVal::F64(0),
        SsaTy::Q32_32 => ConstVal::Q32_32(0),
        SsaTy::I32 => ConstVal::I32(0),
        SsaTy::U32 => ConstVal::U32(0),
        SsaTy::U64 => ConstVal::U64(0),
        SsaTy::Bool => ConstVal::Bool(false),
        other => return Err(format!("LILA-SSA lower: cannot make a zero constant of type {}", other.name())),
    })
}

struct BB {
    id: u32,
    insts: Vec<Inst>,
    term: Option<Term>,
}

struct Builder {
    blocks: Vec<BB>,
    cur: Option<u32>,
    next_reg: u32,
}

impl Builder {
    fn new(first_reg: u32) -> Builder {
        Builder { blocks: vec![BB { id: 0, insts: Vec::new(), term: None }], cur: Some(0), next_reg: first_reg }
    }
    fn new_block(&mut self) -> u32 {
        let id = self.blocks.len() as u32;
        self.blocks.push(BB { id, insts: Vec::new(), term: None });
        id
    }
    fn emit(&mut self, ty: SsaTy, kind: InstKind) -> Result<u32, String> {
        let b = self.cur.ok_or_else(|| "LILA-SSA lower: instruction after terminator".to_string())?;
        let dst = self.next_reg;
        self.next_reg += 1;
        self.blocks[b as usize].insts.push(Inst { dst, ty, kind });
        Ok(dst)
    }
    fn term(&mut self, t: Term) -> Result<(), String> {
        let b = self.cur.ok_or_else(|| "LILA-SSA lower: terminator on a closed block".to_string())?;
        if self.blocks[b as usize].term.is_some() {
            return Err("LILA-SSA lower: block already has a terminator".to_string());
        }
        self.blocks[b as usize].term = Some(t);
        Ok(())
    }
    fn finish(self) -> Result<Vec<Block>, String> {
        let mut out = Vec::with_capacity(self.blocks.len());
        for b in self.blocks {
            let term = b.term.ok_or_else(|| format!("LILA-SSA lower: block {} has no terminator", b.id))?;
            out.push(Block { id: b.id, insts: b.insts, term });
        }
        Ok(out)
    }
}

#[derive(Clone)]
struct Var {
    reg: u32,
    ty: SsaTy,
    entity: Option<usize>,
}

#[derive(Clone, Default)]
struct Env {
    vars: BTreeMap<String, Var>,
}

struct Lower<'a> {
    sym: &'a Sym,
    ret: SsaTy,
}

impl<'a> Lower<'a> {
    fn arr_id(&self, name: &str) -> Result<u32, String> {
        self.sym.garrs.get(name).map(|(id, _)| *id).ok_or_else(|| format!("LILA-SSA lower: '{}' is not a global array", name))
    }

    fn native_arg(&self, b: &mut Builder, env: &Env, e: &Expr) -> Result<u32, String> {
        let (r, t, _) = self.expr(b, env, e)?;
        if !t.is_scalar() || t == SsaTy::Handle {
            return Err(format!("LILA-SSA lower: native argument has illegal type {}", t.name()));
        }
        Ok(r)
    }

    fn cast_to(&self, b: &mut Builder, reg: u32, from: SsaTy, to: SsaTy) -> Result<u32, String> {
        if from == to { return Ok(reg); }
        if !from.is_scalar() || !to.is_scalar() || from == SsaTy::Handle || to == SsaTy::Handle || from == SsaTy::Bool || to == SsaTy::Bool {
            return Err(format!("LILA-SSA lower: cannot cast {} to {}", from.name(), to.name()));
        }
        b.emit(to, InstKind::Cast { src: reg })
    }

    fn coerce_to(&self, b: &mut Builder, reg: u32, from: SsaTy, to: SsaTy) -> Result<u32, String> {
        if from == to { return Ok(reg); }
        // Numeric scalar conversions (including f32 <-> q32_32, the explicit
        // `fixed(...)` / `f32(...)` boundary) are typed `cast` instructions.
        if from.is_num() && to.is_num() {
            return self.cast_to(b, reg, from, to);
        }
        Err(format!("LILA-SSA lower: cannot coerce {} to {}", from.name(), to.name()))
    }

    fn coerce_pair(&self, b: &mut Builder, l: (u32, SsaTy), r: (u32, SsaTy)) -> Result<(u32, u32, SsaTy), String> {
        if l.1 == r.1 { return Ok((l.0, r.0, l.1)); }
        let common = unify_num(l.1, r.1).ok_or_else(|| format!("LILA-SSA lower: cannot unify {} and {}", l.1.name(), r.1.name()))?;
        let lr = self.coerce_to(b, l.0, l.1, common)?;
        let rr = self.coerce_to(b, r.0, r.1, common)?;
        Ok((lr, rr, common))
    }

    fn arith(&self, b: &mut Builder, op: BinOp, l: (u32, SsaTy), r: (u32, SsaTy)) -> Result<(u32, SsaTy), String> {
        let (lr, rr, common) = self.coerce_pair(b, l, r)?;
        if common == SsaTy::F64 {
            let nm = match op {
                BinOp::Add => "f64_add", BinOp::Sub => "f64_sub", BinOp::Mul => "f64_mul", BinOp::Div => "f64_div",
                _ => return Err(format!("LILA-SSA lower: operator {:?} has no f64 lowering", op)),
            };
            let dst = b.emit(SsaTy::F64, InstKind::Builtin { name: nm.to_string(), args: vec![lr, rr] })?;
            return Ok((dst, SsaTy::F64));
        }
        if common == SsaTy::F32 {
            let fop = match op {
                BinOp::Add => F32Op::Add,
                BinOp::Sub => F32Op::Sub,
                BinOp::Mul => F32Op::Mul,
                BinOp::Div => F32Op::Div,
                _ => return Err(format!("LILA-SSA lower: operator {:?} has no f32 lowering", op)),
            };
            let dst = b.emit(SsaTy::F32, InstKind::F32Bin { op: fop, lhs: lr, rhs: rr })?;
            return Ok((dst, SsaTy::F32));
        }
        let iop = match op {
            BinOp::Add => IntOp::Add,
            BinOp::Sub => IntOp::Sub,
            BinOp::Mul => IntOp::Mul,
            BinOp::Div => IntOp::Div,
            BinOp::Mod => IntOp::Mod,
            BinOp::And => IntOp::And,
            BinOp::Or => IntOp::Or,
            BinOp::Xor => IntOp::Xor,
            BinOp::Shl => IntOp::Shl,
            BinOp::Shr | BinOp::UShr => IntOp::Shr,
            _ => return Err(format!("LILA-SSA lower: operator {:?} is not arithmetic", op)),
        };
        let dst = b.emit(common, InstKind::IntBin { op: iop, lhs: lr, rhs: rr })?;
        Ok((dst, common))
    }

    fn cmp(&self, b: &mut Builder, op: BinOp, l: (u32, SsaTy), r: (u32, SsaTy)) -> Result<(u32, SsaTy), String> {
        let (lr, rr, _common) = if l.1 == r.1 {
            (l.0, r.0, l.1)
        } else if l.1.is_num() && r.1.is_num() {
            let c = unify_num(l.1, r.1).ok_or_else(|| "LILA-SSA lower: comparison types do not unify".to_string())?;
            (self.coerce_to(b, l.0, l.1, c)?, self.coerce_to(b, r.0, r.1, c)?, c)
        } else {
            return Err(format!("LILA-SSA lower: cannot compare {} and {}", l.1.name(), r.1.name()));
        };
        let cop = match op {
            BinOp::Eq => CmpOp::Eq,
            BinOp::Ne => CmpOp::Ne,
            BinOp::Lt => CmpOp::Lt,
            BinOp::Gt => CmpOp::Gt,
            BinOp::Le => CmpOp::Le,
            BinOp::Ge => CmpOp::Ge,
            _ => return Err("LILA-SSA lower: not a comparison".to_string()),
        };
        let dst = b.emit(SsaTy::Bool, InstKind::Cmp { op: cop, lhs: lr, rhs: rr })?;
        Ok((dst, SsaTy::Bool))
    }

    fn lower_dom_call(&self, b: &mut Builder, env: &Env, name: &str, args: &[Expr]) -> Result<(u32, SsaTy), String> {
        let (arity, arrs, rk) = dom_sig(name).ok_or_else(|| format!("LILA-SSA lower: unknown DOM op '{}'", name))?;
        if args.len() != arity { return Err(format!("LILA-SSA lower: {} takes {} args", name, arity)); }
        let aux = name.starts_with("dom_canvas_") || name.starts_with("dom_audio_") || name.starts_with("dom_input_");
        let is_ui = name.starts_with("dom_ui_");
        let state_name = if name == "dom_js" || name == "jsrt" { "__dom_ro" } else if aux { "__dom_aux" } else { "__dom_state" };
        let state_id: u32 = if is_ui { 0 } else {
            *self.sym.garrs.get(state_name).map(|x| &x.0)
                .ok_or_else(|| format!("LILA-SSA lower: hidden {} array missing", state_name))?
        };
        let mut extra: u32 = if is_ui || aux { 0 } else { *self.sym.garrs.get("__dom_prog").map(|x| &x.0).unwrap_or(&0) };
        let mut regs = Vec::new();
        for (i, a) in args.iter().enumerate() {
            if arrs.contains(&i) {
                let (id, _) = array_ref(self.sym, a)?;
                extra = id;
            } else {
                regs.push(self.native_arg(b, env, a)?);
            }
        }
        if aux {
            if name == "dom_canvas_fill_text" {
                extra = *self.sym.garrs.get("__dom_prog").map(|x| &x.0).unwrap_or(&0);
            } else if name == "dom_canvas_present" {
                extra = *self.sym.garrs.get("__dom_state").map(|x| &x.0).unwrap_or(&0);
            }
        }
        let rty = match rk { 1 => SsaTy::I32, 2 => SsaTy::F32, _ => SsaTy::Void };
        let dst = b.emit(rty, InstKind::Native { op: name.to_string(), refs: vec![state_id, extra], args: regs })?;
        Ok((dst, rty))
    }

    fn expr(&self, b: &mut Builder, env: &Env, e: &Expr) -> Result<(u32, SsaTy, Option<usize>), String> {
        match e {
            Expr::IntLit(v) => {
                if *v <= i32::MAX as u32 {
                    let r = b.emit(SsaTy::I32, InstKind::Const(ConstVal::I32(*v as i32)))?;
                    Ok((r, SsaTy::I32, None))
                } else {
                    let r = b.emit(SsaTy::U32, InstKind::Const(ConstVal::U32(*v)))?;
                    Ok((r, SsaTy::U32, None))
                }
            }
            Expr::FixLit(raw) => {
                let r = b.emit(SsaTy::Q32_32, InstKind::Const(ConstVal::Q32_32((*raw as i64) << 24)))?;
                Ok((r, SsaTy::Q32_32, None))
            }
            Expr::F32Lit(bits) => {
                let r = b.emit(SsaTy::F32, InstKind::Const(ConstVal::F32(canon_f32_bits(*bits))))?;
                Ok((r, SsaTy::F32, None))
            }
            Expr::F64Lit(bits) => {
                let r = b.emit(SsaTy::F64, InstKind::Const(ConstVal::F64(*bits)))?;
                Ok((r, SsaTy::F64, None))
            }
            Expr::Atom(x) => {
                let dst = b.emit(SsaTy::I32, InstKind::Const(ConstVal::I32(*x as i32)))?;
                Ok((dst, SsaTy::I32, None))
            }
            Expr::BoolLit(v) => {
                let r = b.emit(SsaTy::Bool, InstKind::Const(ConstVal::Bool(*v)))?;
                Ok((r, SsaTy::Bool, None))
            }
            Expr::U64Lit(v) => {
                let r = b.emit(SsaTy::U64, InstKind::Const(ConstVal::U64(*v)))?;
                Ok((r, SsaTy::U64, None))
            }
            Expr::Ident(n) => {
                if let Some(v) = env.vars.get(n) {
                    Ok((v.reg, v.ty, v.entity))
                } else if let Some((tf, ty)) = self.sym.globals.get(n) {
                    let r = b.emit(*ty, InstKind::GlobalLoad { tf: *tf })?;
                    Ok((r, *ty, None))
                } else {
                    Err(format!("LILA-SSA lower: unknown identifier '{}'", n))
                }
            }
            Expr::Index(base, idx) => {
                let (aid, ety) = array_ref(self.sym, base)?;
                let (ir, it, _) = self.expr(b, env, idx)?;
                if !matches!(it, SsaTy::I32 | SsaTy::U32) {
                    return Err(format!("LILA-SSA lower: array index has type {}, want int", it.name()));
                }
                let r = b.emit(ety, InstKind::Native { op: "arr_load".into(), refs: vec![aid], args: vec![ir] })?;
                Ok((r, ety, None))
            }
            Expr::Field(base, name) => {
                let var = match &**base {
                    Expr::Ident(n) => env.vars.get(n),
                    _ => None,
                };
                let v = var.ok_or_else(|| format!("LILA-SSA lower: field '{}' needs an entity local base", name))?;
                let ei = v.entity.ok_or_else(|| format!("LILA-SSA lower: base of '.{}' is not an entity handle", name))?;
                let (tf, ty) = *self.sym.entities[ei]
                    .by_name
                    .get(name)
                    .ok_or_else(|| format!("LILA-SSA lower: entity '{}' has no field '{}'", self.sym.entities[ei].name, name))?;
                let r = b.emit(ty, InstKind::FieldLoad { tf, handle: v.reg })?;
                Ok((r, ty, None))
            }
            Expr::Unary(op, inner) => {
                let (r, t, _) = self.expr(b, env, inner)?;
                match op {
                    ast::UnOp::Not => {
                        if t != SsaTy::Bool {
                            return Err(format!("LILA-SSA lower: '!' expects bool, got {}", t.name()));
                        }
                        let f = b.emit(SsaTy::Bool, InstKind::Const(ConstVal::Bool(false)))?;
                        let dst = b.emit(SsaTy::Bool, InstKind::Cmp { op: CmpOp::Eq, lhs: r, rhs: f })?;
                        Ok((dst, SsaTy::Bool, None))
                    }
                    ast::UnOp::Neg => {
                        if !t.is_num() {
                            return Err(format!("LILA-SSA lower: unary '-' on non-numeric type {}", t.name()));
                        }
                        let z = zero_const(t)?;
                        let zr = b.emit(t, InstKind::Const(z))?;
                        let dst = self.arith(b, BinOp::Sub, (zr, t), (r, t))?;
                        Ok((dst.0, dst.1, None))
                    }
                }
            }
            Expr::Binary(op, lhs, rhs) => {
                let l = self.expr(b, env, lhs)?;
                let r = self.expr(b, env, rhs)?;
                let l2 = (l.0, l.1);
                let r2 = (r.0, r.1);
                match op {
                    BinOp::LAnd | BinOp::LOr => {
                        if l.1 != SsaTy::Bool || r.1 != SsaTy::Bool {
                            return Err("LILA-SSA lower: logical operator needs bool operands".to_string());
                        }
                        let bop = if matches!(op, BinOp::LAnd) { BoolOp::And } else { BoolOp::Or };
                        let dst = b.emit(SsaTy::Bool, InstKind::BoolBin { op: bop, lhs: l.0, rhs: r.0 })?;
                        Ok((dst, SsaTy::Bool, None))
                    }
                    BinOp::Eq | BinOp::Ne | BinOp::Lt | BinOp::Gt | BinOp::Le | BinOp::Ge => {
                        let (dst, ty) = self.cmp(b, *op, l2, r2)?;
                        Ok((dst, ty, None))
                    }
                    _ => {
                        let (dst, ty) = self.arith(b, *op, l2, r2)?;
                        Ok((dst, ty, None))
                    }
                }
            }
            Expr::Ternary(cond, a, c) => {
                let (cr, ct, _) = self.expr(b, env, cond)?;
                if ct != SsaTy::Bool {
                    return Err("LILA-SSA lower: ternary condition must be bool".to_string());
                }
                let then_bb = b.new_block();
                let else_bb = b.new_block();
                b.term(Term::CondBr { cond: cr, then_bb, else_bb })?;
                b.cur = Some(then_bb);
                let (r1, t1, e1) = self.expr(b, env, a)?;
                b.cur = Some(else_bb);
                let (r2, t2, e2) = self.expr(b, env, c)?;
                let common = if t1 == t2 {
                    t1
                } else {
                    unify_num(t1, t2).ok_or_else(|| format!("LILA-SSA lower: ternary arms {} and {} do not unify", t1.name(), t2.name()))?
                };
                b.cur = Some(then_bb);
                let r1 = self.coerce_to(b, r1, t1, common)?;
                b.cur = Some(else_bb);
                let r2 = self.coerce_to(b, r2, t2, common)?;
                let merge = b.new_block();
                b.cur = Some(then_bb);
                b.term(Term::Br(merge))?;
                b.cur = Some(else_bb);
                b.term(Term::Br(merge))?;
                b.cur = Some(merge);
                let dst = b.emit(common, InstKind::Phi { incoming: vec![(then_bb, r1), (else_bb, r2)] })?;
                let ent = if e1 == e2 { e1 } else { None };
                Ok((dst, common, ent))
            }
            Expr::Call(name, args) => {
                if let Some(&fi) = self.sym.fn_index.get(name) {
                    let sig = self.sym.fns[fi].clone();
                    if args.len() != sig.params.len() {
                        return Err(format!("LILA-SSA lower: call '{}' has {} args, want {}", name, args.len(), sig.params.len()));
                    }
                    let mut regs = Vec::with_capacity(args.len());
                    for (a, (_, pty, _)) in args.iter().zip(sig.params.iter()) {
                        let (r, t, _) = self.expr(b, env, a)?;
                        regs.push(self.coerce_to(b, r, t, *pty)?);
                    }
                    if sig.ret == SsaTy::Void {
                        return Err(format!("LILA-SSA lower: call to void fn '{}' used as a value", name));
                    }
                    let dst = b.emit(sig.ret, InstKind::Call { fn_idx: fi as u32, args: regs })?;
                    return Ok((dst, sig.ret, None));
                }
                if name.starts_with("host_") {
                    let sig = crate::host_surface::lookup(name).ok_or_else(|| format!("LILA-SSA lower: unknown host intrinsic '{}'", name))?;
                    if args.len() != sig.params.len() { return Err(format!("LILA-SSA lower: {} takes {} args", name, sig.params.len())); }
                    let mut regs = Vec::new();
                    for a in args { regs.push(self.native_arg(b, env, a)?); }
                    let rty = match sig.ret { crate::host_surface::HT::V => return Err(format!("LILA-SSA lower: void host intrinsic '{}' used as a value", name)), _ => SsaTy::F32 };
                    let dst = b.emit(rty, InstKind::Native { op: name.to_string(), refs: vec![], args: regs })?;
                    return Ok((dst, rty, None));
                }
                if name.starts_with("dom_") || name == "jsrt" {
                    let (dst, ty) = self.lower_dom_call(b, env, name, args)?;
                    if ty == SsaTy::Void {
                        return Err(format!("LILA-SSA lower: void DOM call '{}' used as a value", name));
                    }
                    return Ok((dst, ty, None));
                }
                match name.as_str() {
                    "astar" => {
                        if args.len() != 8 { return Err("LILA-SSA lower: astar takes 8 args".to_string()); }
                        let (g, _) = array_ref(self.sym, &args[0])?;
                        let (p, _) = array_ref(self.sym, &args[3])?;
                        let mut regs = Vec::new();
                        for i in [1usize, 2, 4, 5, 6, 7] { regs.push(self.native_arg(b, env, &args[i])?); }
                        let dst = b.emit(SsaTy::I32, InstKind::Native { op: "astar".into(), refs: vec![g, p], args: regs })?;
                        return Ok((dst, SsaTy::I32, None));
                    }
                    "sim_grid_circle" => {
                        if args.len() != 6 { return Err("LILA-SSA lower: sim_grid_circle takes 6 args".to_string()); }
                        let (pos, _) = array_ref(self.sym, &args[0])?;
                        let (out, _) = array_ref(self.sym, &args[5])?;
                        let mut regs = Vec::new();
                        for i in 1..5 { regs.push(self.native_arg(b, env, &args[i])?); }
                        let dst = b.emit(SsaTy::I32, InstKind::Native { op: "sim_grid_circle".into(), refs: vec![pos, out], args: regs })?;
                        return Ok((dst, SsaTy::I32, None));
                    }
                    "sim_grid_box" => {
                        if args.len() != 7 { return Err("LILA-SSA lower: sim_grid_box takes 7 args".to_string()); }
                        let (pos, _) = array_ref(self.sym, &args[0])?;
                        let (out, _) = array_ref(self.sym, &args[6])?;
                        let mut regs = Vec::new();
                        for i in 1..6 { regs.push(self.native_arg(b, env, &args[i])?); }
                        let dst = b.emit(SsaTy::I32, InstKind::Native { op: "sim_grid_box".into(), refs: vec![pos, out], args: regs })?;
                        return Ok((dst, SsaTy::I32, None));
                    }
                    "phys_add_joint" => {
                        if args.len() != 18 { return Err("LILA-SSA lower: phys_add_joint takes 18 args".to_string()); }
                        let mut regs = Vec::new();
                        for a in args { regs.push(self.native_arg(b, env, a)?); }
                        let dst = b.emit(SsaTy::I32, InstKind::Native { op: "phys_add_joint".into(), refs: vec![], args: regs })?;
                        return Ok((dst, SsaTy::I32, None));
                    }
                    "phys_joint_read" | "phys_trigger_read" => {
                        if args.len() != 3 { return Err(format!("LILA-SSA lower: {} takes 3 args", name)); }
                        let (out, _) = array_ref(self.sym, &args[1])?;
                        let mut regs = Vec::new();
                        regs.push(self.native_arg(b, env, &args[0])?);
                        regs.push(self.native_arg(b, env, &args[2])?);
                        let dst = b.emit(SsaTy::I32, InstKind::Native { op: name.clone(), refs: vec![out], args: regs })?;
                        return Ok((dst, SsaTy::I32, None));
                    }
                    "phys_add_trigger" => {
                        if args.len() != 6 { return Err("LILA-SSA lower: phys_add_trigger takes 6 args".to_string()); }
                        let mut regs = Vec::new();
                        for a in args { regs.push(self.native_arg(b, env, a)?); }
                        let dst = b.emit(SsaTy::I32, InstKind::Native { op: "phys_add_trigger".into(), refs: vec![], args: regs })?;
                        return Ok((dst, SsaTy::I32, None));
                    }
                    "phys_add_body" => {
                        if !matches!(args.len(), 7 | 9 | 10 | 11) {
                            return Err(format!("LILA-SSA lower: phys_add_body takes 7, 9, 10 or 11 args, got {}", args.len()));
                        }
                        let mut refs = Vec::new();
                        let mut skip: Option<usize> = None;
                        if args.len() == 11 {
                            let (qa, _) = array_ref(self.sym, &args[6])?;
                            refs.push(qa);
                            skip = Some(6);
                        }
                        let mut regs = Vec::new();
                        for (i, a) in args.iter().enumerate() {
                            if Some(i) == skip { continue; }
                            regs.push(self.native_arg(b, env, a)?);
                        }
                        let dst = b.emit(SsaTy::I32, InstKind::Native { op: "phys_add_body".into(), refs, args: regs })?;
                        return Ok((dst, SsaTy::I32, None));
                    }
                    "nav_load" => {
                        if args.len() != 11 { return Err("LILA-SSA lower: nav_load takes 11 args".to_string()); }
                        let (cells, _) = array_ref(self.sym, &args[9])?;
                        let (st, _) = array_ref(self.sym, &args[10])?;
                        let mut regs = Vec::new();
                        for a in &args[0..9] { regs.push(self.native_arg(b, env, a)?); }
                        let dst = b.emit(SsaTy::I32, InstKind::Native { op: "nav_load".into(), refs: vec![cells, st], args: regs })?;
                        return Ok((dst, SsaTy::I32, None));
                    }
                    "nav_agent_init" | "nav_set_goal" => {
                        if args.len() != 3 { return Err(format!("LILA-SSA lower: {} takes 3 args", name)); }
                        let mut regs = Vec::new();
                        for a in args { regs.push(self.native_arg(b, env, a)?); }
                        let dst = b.emit(SsaTy::I32, InstKind::Native { op: name.clone(), refs: vec![], args: regs })?;
                        return Ok((dst, SsaTy::I32, None));
                    }
                    "nav_path_len" => {
                        if args.len() != 1 { return Err("LILA-SSA lower: nav_path_len takes 1 arg".to_string()); }
                        let regs = vec![self.native_arg(b, env, &args[0])?];
                        let dst = b.emit(SsaTy::I32, InstKind::Native { op: "nav_path_len".into(), refs: vec![], args: regs })?;
                        return Ok((dst, SsaTy::I32, None));
                    }
                    "nav_agent_read" => {
                        if args.len() != 2 { return Err("LILA-SSA lower: nav_agent_read takes 2 args".to_string()); }
                        let mut regs = Vec::new();
                        for a in args { regs.push(self.native_arg(b, env, a)?); }
                        let dst = b.emit(SsaTy::Q32_32, InstKind::Native { op: "nav_agent_read".into(), refs: vec![], args: regs })?;
                        return Ok((dst, SsaTy::Q32_32, None));
                    }
                    "nav_avoid_step" => {
                        if !args.is_empty() { return Err("LILA-SSA lower: nav_avoid_step takes 0 args".to_string()); }
                        let dst = b.emit(SsaTy::I32, InstKind::Native { op: "nav_avoid_step".into(), refs: vec![], args: vec![] })?;
                        return Ok((dst, SsaTy::I32, None));
                    }
                    "skel_load" => {
                        if args.len() != 2 { return Err("LILA-SSA lower: skel_load takes 2 args".to_string()); }
                        let (da, _) = array_ref(self.sym, &args[0])?;
                        let (sa, _) = array_ref(self.sym, &args[1])?;
                        let dst = b.emit(SsaTy::I32, InstKind::Native { op: "skel_load".into(), refs: vec![da, sa], args: vec![] })?;
                        return Ok((dst, SsaTy::I32, None));
                    }
                    "skel_step" => {
                        if args.len() != 4 { return Err("LILA-SSA lower: skel_step takes 4 args".to_string()); }
                        let mut regs = Vec::new();
                        for a in args { regs.push(self.native_arg(b, env, a)?); }
                        let dst = b.emit(SsaTy::I32, InstKind::Native { op: "skel_step".into(), refs: vec![], args: regs })?;
                        return Ok((dst, SsaTy::I32, None));
                    }
                    "ik_two_bone" => {
                        if args.len() != 7 { return Err("LILA-SSA lower: ik_two_bone takes 7 args".to_string()); }
                        let mut regs = Vec::new();
                        for a in args { regs.push(self.native_arg(b, env, a)?); }
                        let dst = b.emit(SsaTy::I32, InstKind::Native { op: "ik_two_bone".into(), refs: vec![], args: regs })?;
                        return Ok((dst, SsaTy::I32, None));
                    }
                    "gltf_load" => {
                        if args.len() != 2 { return Err("LILA-SSA lower: gltf_load takes 2 args".to_string()); }
                        let (da, _) = array_ref(self.sym, &args[0])?;
                        let (sa, _) = array_ref(self.sym, &args[1])?;
                        let dst = b.emit(SsaTy::I32, InstKind::Native { op: "gltf_load".into(), refs: vec![da, sa], args: vec![] })?;
                        return Ok((dst, SsaTy::I32, None));
                    }
                    "tile_load" => {
                        if args.len() != 1 { return Err("LILA-SSA lower: tile_load takes 1 arg".to_string()); }
                        let (da, _) = array_ref(self.sym, &args[0])?;
                        let dst = b.emit(SsaTy::I32, InstKind::Native { op: "tile_load".into(), refs: vec![da], args: vec![] })?;
                        return Ok((dst, SsaTy::I32, None));
                    }
                    "tile_solid_at" => {
                        if args.len() != 2 { return Err("LILA-SSA lower: tile_solid_at takes 2 args".to_string()); }
                        let mut regs = Vec::new();
                        for a in args { regs.push(self.native_arg(b, env, a)?); }
                        let dst = b.emit(SsaTy::I32, InstKind::Native { op: "tile_solid_at".into(), refs: vec![], args: regs })?;
                        return Ok((dst, SsaTy::I32, None));
                    }
                    "tile_draw" => {
                        if args.len() != 3 { return Err("LILA-SSA lower: tile_draw takes 3 args".to_string()); }
                        let mut regs = Vec::new();
                        for a in args { regs.push(self.native_arg(b, env, a)?); }
                        let dst = b.emit(SsaTy::I32, InstKind::Native { op: "tile_draw".into(), refs: vec![], args: regs })?;
                        return Ok((dst, SsaTy::I32, None));
                    }
                    _ => {}
                }
                if !BUILTIN_NAMES.contains(&name.as_str()) {
                    return Err(format!("LILA-SSA lower: unknown function/builtin '{}'", name));
                }
                let mut vals = Vec::with_capacity(args.len());
                for a in args {
                    let (r, t, _) = self.expr(b, env, a)?;
                    vals.push((r, t));
                }
                match name.as_str() {
                    "f32" | "sector_f32" | "f64" | "fixed" | "int" => {
                        if vals.len() != 1 {
                            return Err(format!("LILA-SSA lower: cast builtin '{}' takes 1 arg", name));
                        }
                        let to = match name.as_str() {
                            "f32" | "sector_f32" => SsaTy::F32,
                            "f64" => SsaTy::F64,
                            "fixed" => SsaTy::Q32_32,
                            _ => SsaTy::I32,
                        };
                        let r = self.coerce_to(b, vals[0].0, vals[0].1, to)?;
                        return Ok((r, to, None));
                    }
                    "fma" => {
                        if vals.len() != 3 {
                            return Err("LILA-SSA lower: fma takes 3 args".to_string());
                        }
                        let a = self.coerce_to(b, vals[0].0, vals[0].1, SsaTy::F32)?;
                        let p = self.coerce_to(b, vals[1].0, vals[1].1, SsaTy::F32)?;
                        let c = self.coerce_to(b, vals[2].0, vals[2].1, SsaTy::F32)?;
                        let dst = b.emit(SsaTy::F32, InstKind::F32Fma { a, b: p, c })?;
                        return Ok((dst, SsaTy::F32, None));
                    }
                    _ => {}
                }
                let tys: Vec<SsaTy> = vals.iter().map(|v| v.1).collect();
                let rty = builtin_ret_ty(name, &tys)?;
                let dst = b.emit(rty, InstKind::Builtin { name: name.clone(), args: vals.iter().map(|v| v.0).collect() })?;
                Ok((dst, rty, None))
            }
            Expr::Spawn(tyname, fields) => {
                let ei = *self
                    .sym
                    .ent_index
                    .get(tyname)
                    .ok_or_else(|| format!("LILA-SSA lower: spawn of unknown entity '{}'", tyname))?;
                let h = b.emit(SsaTy::Handle, InstKind::Spawn { entity: ei as u32 })?;
                for (fname, fe) in fields {
                    let (tf, fty) = *self.sym.entities[ei]
                        .by_name
                        .get(fname)
                        .ok_or_else(|| format!("LILA-SSA lower: entity '{}' has no field '{}'", tyname, fname))?;
                    let (r, t, _) = self.expr(b, env, fe)?;
                    let r = self.coerce_to(b, r, t, fty)?;
                    let r = if fty == SsaTy::F32 { b.emit(SsaTy::F32, InstKind::CanonF32 { src: r })? } else { r };
                    b.emit(SsaTy::Void, InstKind::FieldStore { tf, handle: h, val: r })?;
                }
                Ok((h, SsaTy::Handle, Some(ei)))
            }
            other => Err(format!("LILA-SSA lower: expression {:?} has no SSA mapping yet", other)),
        }
    }

    fn stmts(&self, b: &mut Builder, env: &mut Env, list: &[Stmt]) -> Result<bool, String> {
        for s in list {
            if b.cur.is_none() {
                return Ok(false);
            }
            let falls = self.stmt(b, env, s)?;
            if !falls {
                return Ok(false);
            }
        }
        Ok(b.cur.is_some())
    }

    fn stmt(&self, b: &mut Builder, env: &mut Env, s: &Stmt) -> Result<bool, String> {
        match s {
            Stmt::At { inner, .. } => self.stmt(b, env, inner),
            Stmt::Let(name, e) => {
                let (reg, ty, ent) = self.expr(b, env, e)?;
                env.vars.insert(name.clone(), Var { reg, ty, entity: ent });
                Ok(true)
            }
            Stmt::Assign(target, op, e) => {
                let (rhs_reg, rhs_ty, rhs_ent) = self.expr(b, env, e)?;
                match target {
                    Expr::Ident(name) => {
                        if let Some(v) = env.vars.get(name).cloned() {
                            let (new_reg, new_ty) = if matches!(op, AssignOp::Set) {
                                let r = self.coerce_to(b, rhs_reg, rhs_ty, v.ty)?;
                                (r, v.ty)
                            } else {
                                let bop = assign_binop(*op)?;
                                let (res, rty) = self.arith(b, bop, (v.reg, v.ty), (rhs_reg, rhs_ty))?;
                                (self.coerce_to(b, res, rty, v.ty)?, v.ty)
                            };
                            let ent = rhs_ent.or(v.entity);
                            env.vars.insert(name.clone(), Var { reg: new_reg, ty: new_ty, entity: ent });
                            Ok(true)
                        } else if let Some((tf, gty)) = self.sym.globals.get(name).copied() {
                            let mut val = (rhs_reg, rhs_ty);
                            if !matches!(op, AssignOp::Set) {
                                let old = b.emit(gty, InstKind::GlobalLoad { tf })?;
                                let bop = assign_binop(*op)?;
                                let res = self.arith(b, bop, (old, gty), val)?;
                                val = res;
                            }
                            let r = self.coerce_to(b, val.0, val.1, gty)?;
                            let r = if gty == SsaTy::F32 { b.emit(SsaTy::F32, InstKind::CanonF32 { src: r })? } else { r };
                            b.emit(SsaTy::Void, InstKind::GlobalStore { tf, val: r })?;
                            Ok(true)
                        } else {
                            Err(format!("LILA-SSA lower: assignment to unknown '{}'", name))
                        }
                    }
                    Expr::Index(base, idx) => {
                        let (aid, ety) = array_ref(self.sym, base)?;
                        let (ir, it, _) = self.expr(b, env, idx)?;
                        if !matches!(it, SsaTy::I32 | SsaTy::U32) {
                            return Err(format!("LILA-SSA lower: array index has type {}, want int", it.name()));
                        }
                        let ir = if it == SsaTy::I32 { ir } else { self.coerce_to(b, ir, it, SsaTy::I32)? };
                        let mut val = (rhs_reg, rhs_ty);
                        if !matches!(op, AssignOp::Set) {
                            let old = b.emit(ety, InstKind::Native { op: "arr_load".into(), refs: vec![aid], args: vec![ir] })?;
                            let bop = assign_binop(*op)?;
                            let res = self.arith(b, bop, (old, ety), val)?;
                            val = res;
                        }
                        let r = self.coerce_to(b, val.0, val.1, ety)?;
                        let r = if ety == SsaTy::F32 { b.emit(SsaTy::F32, InstKind::CanonF32 { src: r })? } else { r };
                        b.emit(SsaTy::Void, InstKind::Native { op: "arr_store".into(), refs: vec![aid], args: vec![ir, r] })?;
                        Ok(true)
                    }
                    Expr::Field(base, fname) => {
                        let var = match &**base {
                            Expr::Ident(n) => env.vars.get(n).cloned(),
                            _ => None,
                        };
                        let v = var.ok_or_else(|| format!("LILA-SSA lower: field assignment '.{}' needs an entity local base", fname))?;
                        let ei = v.entity.ok_or_else(|| format!("LILA-SSA lower: base of '.{}' is not an entity handle", fname))?;
                        let (tf, fty) = *self.sym.entities[ei]
                            .by_name
                            .get(fname)
                            .ok_or_else(|| format!("LILA-SSA lower: entity '{}' has no field '{}'", self.sym.entities[ei].name, fname))?;
                        let mut val = (rhs_reg, rhs_ty);
                        if !matches!(op, AssignOp::Set) {
                            let old = b.emit(fty, InstKind::FieldLoad { tf, handle: v.reg })?;
                            let bop = assign_binop(*op)?;
                            let res = self.arith(b, bop, (old, fty), val)?;
                            val = res;
                        }
                        let r = self.coerce_to(b, val.0, val.1, fty)?;
                        let r = if fty == SsaTy::F32 { b.emit(SsaTy::F32, InstKind::CanonF32 { src: r })? } else { r };
                        b.emit(SsaTy::Void, InstKind::FieldStore { tf, handle: v.reg, val: r })?;
                        Ok(true)
                    }
                    other => Err(format!("LILA-SSA lower: assignment target {:?} has no SSA mapping yet", other)),
                }
            }
            Stmt::If(cond, then_s, else_s) => {
                let (cr, ct, _) = self.expr(b, env, cond)?;
                if ct != SsaTy::Bool {
                    return Err(format!("LILA-SSA lower: if condition must be bool, got {}", ct.name()));
                }
                let pre = env.clone();
                let then_bb = b.new_block();
                let else_bb = b.new_block();
                b.term(Term::CondBr { cond: cr, then_bb, else_bb })?;
                b.cur = Some(then_bb);
                let mut env_t = pre.clone();
                let ft = self.stmts(b, &mut env_t, then_s)?;
                let then_end = b.cur;
                b.cur = Some(else_bb);
                let mut env_e = pre.clone();
                let fe = self.stmts(b, &mut env_e, else_s)?;
                let else_end = b.cur;
                match (ft, fe) {
                    (false, false) => {
                        b.cur = None;
                        Ok(false)
                    }
                    (true, false) => {
                        *env = env_t;
                        b.cur = then_end;
                        Ok(true)
                    }
                    (false, true) => {
                        *env = env_e;
                        b.cur = else_end;
                        Ok(true)
                    }
                    (true, true) => {
                        let merge = b.new_block();
                        b.cur = then_end;
                        let tb = then_end.unwrap();
                        b.term(Term::Br(merge))?;
                        b.cur = else_end;
                        let eb = else_end.unwrap();
                        b.term(Term::Br(merge))?;
                        let mut merged = Env::default();
                        for (name, vt) in env_t.vars.iter() {
                            if let Some(ve) = env_e.vars.get(name) {
                                if vt.ty != ve.ty {
                                    return Err(format!("LILA-SSA lower: branch variable '{}' changed type {} -> {}", name, vt.ty.name(), ve.ty.name()));
                                }
                                if vt.reg == ve.reg {
                                    merged.vars.insert(name.clone(), vt.clone());
                                } else {
                                    b.cur = Some(merge);
                                    let dst = b.emit(vt.ty, InstKind::Phi { incoming: vec![(tb, vt.reg), (eb, ve.reg)] })?;
                                    let ent = if vt.entity == ve.entity { vt.entity } else { None };
                                    merged.vars.insert(name.clone(), Var { reg: dst, ty: vt.ty, entity: ent });
                                }
                            }
                        }
                        b.cur = Some(merge);
                        *env = merged;
                        Ok(true)
                    }
                }
            }
            Stmt::While(cond, body) => {
                let pre_bb = b.cur.ok_or_else(|| "LILA-SSA lower: while without an open block".to_string())?;
                let header = b.new_block();
                let body_bb = b.new_block();
                let exit_bb = b.new_block();
                b.term(Term::Br(header))?;
                b.cur = Some(header);
                let mut env_h = Env::default();
                let mut phis: Vec<(String, u32)> = Vec::new();
                for (name, v) in env.vars.iter() {
                    let dst = b.emit(v.ty, InstKind::Phi { incoming: vec![(pre_bb, v.reg)] })?;
                    env_h.vars.insert(name.clone(), Var { reg: dst, ty: v.ty, entity: v.entity });
                    phis.push((name.clone(), dst));
                }
                let (cr, ct, _) = self.expr(b, &env_h, cond)?;
                if ct != SsaTy::Bool {
                    return Err(format!("LILA-SSA lower: while condition must be bool, got {}", ct.name()));
                }
                b.term(Term::CondBr { cond: cr, then_bb: body_bb, else_bb: exit_bb })?;
                b.cur = Some(body_bb);
                let mut env_b = env_h.clone();
                let falls = self.stmts(b, &mut env_b, body)?;
                if falls {
                    let latch = b.cur.ok_or_else(|| "LILA-SSA lower: while body lost its block".to_string())?;
                    b.term(Term::Br(header))?;
                    for (name, phi_dst) in &phis {
                        let nv = env_b.vars.get(name).ok_or_else(|| format!("LILA-SSA lower: while body dropped variable '{}'", name))?;
                        append_phi_incoming(&mut b.blocks[header as usize].insts, *phi_dst, latch, nv.reg)?;
                    }
                }
                b.cur = Some(exit_bb);
                *env = env_h;
                Ok(true)
            }
            Stmt::ForNum(var, from, to, body) => {
                let (fr, ft, _) = self.expr(b, env, from)?;
                let fr = self.coerce_to(b, fr, ft, SsaTy::I32)?;
                let (tr, tt, _) = self.expr(b, env, to)?;
                let tr = self.coerce_to(b, tr, tt, SsaTy::I32)?;
                let pre_bb = b.cur.ok_or_else(|| "LILA-SSA lower: for without an open block".to_string())?;
                let header = b.new_block();
                let body_bb = b.new_block();
                let exit_bb = b.new_block();
                b.term(Term::Br(header))?;
                b.cur = Some(header);
                let mut env_h = Env::default();
                let mut phis: Vec<(String, u32, bool)> = Vec::new();
                for (name, v) in env.vars.iter() {
                    let dst = b.emit(v.ty, InstKind::Phi { incoming: vec![(pre_bb, v.reg)] })?;
                    env_h.vars.insert(name.clone(), Var { reg: dst, ty: v.ty, entity: v.entity });
                    phis.push((name.clone(), dst, false));
                }
                let counter = b.emit(SsaTy::I32, InstKind::Phi { incoming: vec![(pre_bb, fr)] })?;
                env_h.vars.insert(var.clone(), Var { reg: counter, ty: SsaTy::I32, entity: None });
                phis.push((var.clone(), counter, true));
                let cond = b.emit(SsaTy::Bool, InstKind::Cmp { op: CmpOp::Lt, lhs: counter, rhs: tr })?;
                b.term(Term::CondBr { cond, then_bb: body_bb, else_bb: exit_bb })?;
                b.cur = Some(body_bb);
                let mut env_b = env_h.clone();
                let falls = self.stmts(b, &mut env_b, body)?;
                if falls {
                    let latch = b.cur.ok_or_else(|| "LILA-SSA lower: for body lost its block".to_string())?;
                    let one = b.emit(SsaTy::I32, InstKind::Const(ConstVal::I32(1)))?;
                    let next_c = b.emit(SsaTy::I32, InstKind::IntBin { op: IntOp::Add, lhs: counter, rhs: one })?;
                    b.term(Term::Br(header))?;
                    for (name, phi_dst, is_counter) in &phis {
                        if *is_counter {
                            append_phi_incoming(&mut b.blocks[header as usize].insts, *phi_dst, latch, next_c)?;
                        } else {
                            let nv = env_b.vars.get(name).ok_or_else(|| format!("LILA-SSA lower: for body dropped variable '{}'", name))?;
                            append_phi_incoming(&mut b.blocks[header as usize].insts, *phi_dst, latch, nv.reg)?;
                        }
                    }
                }
                b.cur = Some(exit_bb);
                let mut out_env = env_h;
                out_env.vars.remove(var);
                *env = out_env;
                Ok(true)
            }
            Stmt::For(var, _ty, body) => {
                // Entity for-loops: handle iteration lowers to a Phi-headed loop.
                // Slice 1 covers numeric/while/if control flow; entity handles
                // are emitted by future slices through the same Handle type.
                let _ = (var, body);
                Err("LILA-SSA lower: entity for-loops are not mapped yet (Slice 1 covers numeric control flow)".to_string())
            }
            Stmt::Return(opt) => {
                match (self.ret, opt) {
                    (SsaTy::Void, None) => b.term(Term::Ret(None))?,
                    (SsaTy::Void, Some(e)) => {
                        let _ = self.expr(b, env, e)?;
                        return Err("LILA-SSA lower: void function returns a value".to_string());
                    }
                    (rt, Some(e)) => {
                        let (r, t, _) = self.expr(b, env, e)?;
                        let r = self.coerce_to(b, r, t, rt)?;
                        b.term(Term::Ret(Some(r)))?;
                    }
                    (rt, None) => {
                        let z = zero_const(rt)?;
                        let r = b.emit(rt, InstKind::Const(z))?;
                        b.term(Term::Ret(Some(r)))?;
                    }
                }
                b.cur = None;
                Ok(false)
            }
            Stmt::Spawn(tyname, fields) => {
                let ei = *self
                    .sym
                    .ent_index
                    .get(tyname)
                    .ok_or_else(|| format!("LILA-SSA lower: spawn of unknown entity '{}'", tyname))?;
                let h = b.emit(SsaTy::Handle, InstKind::Spawn { entity: ei as u32 })?;
                for (fname, fe) in fields {
                    let (r, t, _) = self.expr(b, env, fe)?;
                    if let Some((tf, fty)) = self.sym.entities[ei].by_name.get(fname).copied() {
                        let r = self.coerce_to(b, r, t, fty)?;
                        let r = if fty == SsaTy::F32 { b.emit(SsaTy::F32, InstKind::CanonF32 { src: r })? } else { r };
                        b.emit(SsaTy::Void, InstKind::FieldStore { tf, handle: h, val: r })?;
                    } else if let Some(code) = special_spawn_field(fname) {
                        if !t.is_scalar() || t == SsaTy::Handle {
                            return Err(format!("LILA-SSA lower: spawn field '{}' has illegal type {}", fname, t.name()));
                        }
                        let r = if t == SsaTy::F32 { b.emit(SsaTy::F32, InstKind::CanonF32 { src: r })? } else { r };
                        b.emit(SsaTy::Void, InstKind::Native { op: "spawn_field".into(), refs: vec![code], args: vec![h, r] })?;
                    } else {
                        return Err(format!("LILA-SSA lower: entity '{}' has no field '{}'", tyname, fname));
                    }
                }
                Ok(true)
            }
            Stmt::PhysReset => {
                b.emit(SsaTy::Void, InstKind::Native { op: "phys_reset".into(), refs: vec![], args: vec![] })?;
                Ok(true)
            }
            Stmt::PhysAddBox { cx, cy, cz, hx, hy, hz, q, qoff } => {
                let aid = self.arr_id(q)?;
                let args = vec![
                    self.native_arg(b, env, cx)?, self.native_arg(b, env, cy)?, self.native_arg(b, env, cz)?,
                    self.native_arg(b, env, hx)?, self.native_arg(b, env, hy)?, self.native_arg(b, env, hz)?,
                    self.native_arg(b, env, qoff)?,
                ];
                b.emit(SsaTy::Void, InstKind::Native { op: "phys_add_box".into(), refs: vec![aid], args })?;
                Ok(true)
            }
            Stmt::PhysAddSphere { cx, cy, cz, r } => {
                let args = vec![self.native_arg(b, env, cx)?, self.native_arg(b, env, cy)?, self.native_arg(b, env, cz)?, self.native_arg(b, env, r)?];
                b.emit(SsaTy::Void, InstKind::Native { op: "phys_add_sphere".into(), refs: vec![], args })?;
                Ok(true)
            }
            Stmt::PhysAddCapsule { ax, ay, az, bx, by, bz, r } => {
                let args = vec![
                    self.native_arg(b, env, ax)?, self.native_arg(b, env, ay)?, self.native_arg(b, env, az)?,
                    self.native_arg(b, env, bx)?, self.native_arg(b, env, by)?, self.native_arg(b, env, bz)?,
                    self.native_arg(b, env, r)?,
                ];
                b.emit(SsaTy::Void, InstKind::Native { op: "phys_add_capsule".into(), refs: vec![], args })?;
                Ok(true)
            }
            Stmt::PhysHit { out, off, index } => {
                let aid = self.arr_id(out)?;
                let args = vec![self.native_arg(b, env, off)?, self.native_arg(b, env, index)?];
                b.emit(SsaTy::Void, InstKind::Native { op: "phys_hit".into(), refs: vec![aid], args })?;
                Ok(true)
            }
            Stmt::PhysRayHit { out, off } => {
                let aid = self.arr_id(out)?;
                let args = vec![self.native_arg(b, env, off)?];
                b.emit(SsaTy::Void, InstKind::Native { op: "phys_ray_hit".into(), refs: vec![aid], args })?;
                Ok(true)
            }
            Stmt::PhysGravity { x, y, z } => {
                let args = vec![self.native_arg(b, env, x)?, self.native_arg(b, env, y)?, self.native_arg(b, env, z)?];
                b.emit(SsaTy::Void, InstKind::Native { op: "phys_gravity".into(), refs: vec![], args })?;
                Ok(true)
            }
            Stmt::PhysSetBodyVel { id, vx, vy, vz } => {
                let args = vec![self.native_arg(b, env, id)?, self.native_arg(b, env, vx)?, self.native_arg(b, env, vy)?, self.native_arg(b, env, vz)?];
                b.emit(SsaTy::Void, InstKind::Native { op: "phys_set_body_vel".into(), refs: vec![], args })?;
                Ok(true)
            }
            Stmt::PhysGetBodyPos { id, out, off } => {
                let aid = self.arr_id(out)?;
                let args = vec![self.native_arg(b, env, id)?, self.native_arg(b, env, off)?];
                b.emit(SsaTy::Void, InstKind::Native { op: "phys_get_body_pos".into(), refs: vec![aid], args })?;
                Ok(true)
            }
            Stmt::PhysGetBodyVel { id, out, off } => {
                let aid = self.arr_id(out)?;
                let args = vec![self.native_arg(b, env, id)?, self.native_arg(b, env, off)?];
                b.emit(SsaTy::Void, InstKind::Native { op: "phys_get_body_vel".into(), refs: vec![aid], args })?;
                Ok(true)
            }
            Stmt::PhysSetBodyAngVel { id, wx, wy, wz } => {
                let args = vec![self.native_arg(b, env, id)?, self.native_arg(b, env, wx)?, self.native_arg(b, env, wy)?, self.native_arg(b, env, wz)?];
                b.emit(SsaTy::Void, InstKind::Native { op: "phys_set_body_ang_vel".into(), refs: vec![], args })?;
                Ok(true)
            }
            Stmt::PhysGetBodyAngVel { id, out, off } => {
                let aid = self.arr_id(out)?;
                let args = vec![self.native_arg(b, env, id)?, self.native_arg(b, env, off)?];
                b.emit(SsaTy::Void, InstKind::Native { op: "phys_get_body_ang_vel".into(), refs: vec![aid], args })?;
                Ok(true)
            }
            Stmt::PhysGetBodyRot { id, out, off } => {
                let aid = self.arr_id(out)?;
                let args = vec![self.native_arg(b, env, id)?, self.native_arg(b, env, off)?];
                b.emit(SsaTy::Void, InstKind::Native { op: "phys_get_body_rot".into(), refs: vec![aid], args })?;
                Ok(true)
            }
            Stmt::PhysApplyImpulse { id, ix, iy, iz, px, py, pz } => {
                let args = vec![self.native_arg(b, env, id)?, self.native_arg(b, env, ix)?, self.native_arg(b, env, iy)?, self.native_arg(b, env, iz)?, self.native_arg(b, env, px)?, self.native_arg(b, env, py)?, self.native_arg(b, env, pz)?];
                b.emit(SsaTy::Void, InstKind::Native { op: "phys_apply_impulse".into(), refs: vec![], args })?;
                Ok(true)
            }
            Stmt::PhysApplyTorqueImpulse { id, tx, ty, tz } => {
                let args = vec![self.native_arg(b, env, id)?, self.native_arg(b, env, tx)?, self.native_arg(b, env, ty)?, self.native_arg(b, env, tz)?];
                b.emit(SsaTy::Void, InstKind::Native { op: "phys_apply_torque_impulse".into(), refs: vec![], args })?;
                Ok(true)
            }
            Stmt::PhysSetSolver { iterations, slop, threshold } => {
                let args = vec![self.native_arg(b, env, iterations)?, self.native_arg(b, env, slop)?, self.native_arg(b, env, threshold)?];
                b.emit(SsaTy::Void, InstKind::Native { op: "phys_set_solver".into(), refs: vec![], args })?;
                Ok(true)
            }
            Stmt::Kill(e) => {
                let (r, t, _) = self.expr(b, env, e)?;
                if t != SsaTy::Handle {
                    return Err(format!("LILA-SSA lower: kill expects a handle, got {}", t.name()));
                }
                b.emit(SsaTy::Void, InstKind::Kill { handle: r })?;
                Ok(true)
            }
            Stmt::DrawQ { kind, arch, x, y, z, r, tok, rgba, obox, .. } => {
                let mut args = Vec::with_capacity(10);
                let mesh_kind = crate::gen_spec_registry::drawq_kind_id("mesh");
                let terrain_kind = crate::gen_spec_registry::drawq_kind_id("terrain");
                let light_kind = crate::gen_spec_registry::drawq_kind_id("light");
                let exprs: Vec<&Expr> = if let Some(o) = obox {
                    if (mesh_kind.is_some() && *kind == mesh_kind) || (terrain_kind.is_some() && *kind == terrain_kind) || (light_kind.is_some() && *kind == light_kind) {
                        vec![x, y, z, r, tok, &o.rx, &o.ry, &o.rz, rgba]
                    } else {
                        vec![x, y, z, &o.hx, &o.hy, &o.hz, &o.rx, &o.ry, &o.rz, rgba]
                    }
                } else {
                    vec![x, y, z, r, tok, rgba]
                };
                for e in exprs {
                    let (reg, t, _) = self.expr(b, env, e)?;
                    if !t.is_scalar() || t == SsaTy::Handle {
                        return Err(format!("LILA-SSA lower: drawq argument has illegal type {}", t.name()));
                    }
                    args.push(reg);
                }
                b.emit(SsaTy::Void, InstKind::DrawQ { arch: *arch, args })?;
                Ok(true)
            }
            Stmt::CallStmt(name, args) => {
                if name.starts_with("host_") {
                    let sig = crate::host_surface::lookup(name).ok_or_else(|| format!("LILA-SSA lower: unknown host intrinsic '{}'", name))?;
                    if args.len() != sig.params.len() { return Err(format!("LILA-SSA lower: {} takes {} args", name, sig.params.len())); }
                    let mut regs = Vec::new();
                    for a in args { regs.push(self.native_arg(b, env, a)?); }
                    let rty = match sig.ret { crate::host_surface::HT::V => SsaTy::Void, _ => SsaTy::F32 };
                    b.emit(rty, InstKind::Native { op: name.to_string(), refs: vec![], args: regs })?;
                    return Ok(true);
                }
                if name.starts_with("dom_") || name == "jsrt" {
                    let _ = self.lower_dom_call(b, env, name, args)?;
                    return Ok(true);
                }
                if name == "kill" {
                    if args.len() != 1 {
                        return Err("LILA-SSA lower: kill() takes 1 arg".to_string());
                    }
                    let (r, t, _) = self.expr(b, env, &args[0])?;
                    if t != SsaTy::Handle {
                        return Err("LILA-SSA lower: kill() expects a handle".to_string());
                    }
                    b.emit(SsaTy::Void, InstKind::Kill { handle: r })?;
                    return Ok(true);
                }
                if let Some(&fi) = self.sym.fn_index.get(name) {
                    let sig = self.sym.fns[fi].clone();
                    if args.len() != sig.params.len() {
                        return Err(format!("LILA-SSA lower: call '{}' has {} args, want {}", name, args.len(), sig.params.len()));
                    }
                    let mut regs = Vec::with_capacity(args.len());
                    for (a, (_, pty, _)) in args.iter().zip(sig.params.iter()) {
                        let (r, t, _) = self.expr(b, env, a)?;
                        regs.push(self.coerce_to(b, r, t, *pty)?);
                    }
                    b.emit(sig.ret, InstKind::Call { fn_idx: fi as u32, args: regs })?;
                    return Ok(true);
                }
                if name == "lua_pad" {
                    let n: u32 = match args.first() {
                        Some(ast::Expr::IntLit(v)) => *v,
                        _ => return Err("LILA-SSA lower: lua_pad(N) needs an integer literal".to_string()),
                    };
                    if args.len() != 1 || n == 0 || n > 4096 {
                        return Err("LILA-SSA lower: lua_pad(N) takes one literal 1..=4096".to_string());
                    }
                    b.emit(SsaTy::Void, InstKind::Builtin { name: format!("lua_pad_{}", n), args: vec![] })?;
                    return Ok(true);
                }
                if BUILTIN_NAMES.contains(&name.as_str()) {
                    let mut vals = Vec::new();
                    let mut tys = Vec::new();
                    for a in args {
                        let (r, t, _) = self.expr(b, env, a)?;
                        if !t.is_scalar() || t == SsaTy::Handle {
                            return Err(format!("LILA-SSA lower: builtin '{}' argument has illegal type {}", name, t.name()));
                        }
                        vals.push(r);
                        tys.push(t);
                    }
                    let rty = builtin_ret_ty(name, &tys)?;
                    b.emit(rty, InstKind::Builtin { name: name.clone(), args: vals })?;
                    return Ok(true);
                }
                Err(format!("LILA-SSA lower: call statement to unknown '{}'", name))
            }
            other => Err(format!("LILA-SSA lower: statement {:?} has no SSA mapping yet", other)),
        }
    }
}

fn assign_binop(op: AssignOp) -> Result<BinOp, String> {
    Ok(match op {
        AssignOp::Set => return Err("LILA-SSA lower: Set is not a compound operator".to_string()),
        AssignOp::Add => BinOp::Add,
        AssignOp::Sub => BinOp::Sub,
        AssignOp::Mul => BinOp::Mul,
        AssignOp::Div => BinOp::Div,
        AssignOp::Mod => BinOp::Mod,
        AssignOp::And => BinOp::And,
        AssignOp::Or => BinOp::Or,
        AssignOp::Xor => BinOp::Xor,
        AssignOp::Shl => BinOp::Shl,
        AssignOp::Shr | AssignOp::UShr => BinOp::Shr,
    })
}

fn append_phi_incoming(insts: &mut [Inst], dst: Reg, pred: u32, reg: Reg) -> Result<(), String> {
    for inst in insts.iter_mut() {
        if inst.dst == dst {
            if let InstKind::Phi { incoming } = &mut inst.kind {
                incoming.push((pred, reg));
                return Ok(());
            }
        }
    }
    Err(format!("LILA-SSA lower: Phi %{} not found in header", dst))
}

// ============================================================================
// tests
// ============================================================================

#[cfg(test)]
mod tests {
    use super::*;

    fn const_i32(dst: Reg, v: i32) -> Inst {
        Inst { dst, ty: SsaTy::I32, kind: InstKind::Const(ConstVal::I32(v)) }
    }
    fn const_f32(dst: Reg, bits: u32) -> Inst {
        Inst { dst, ty: SsaTy::F32, kind: InstKind::Const(ConstVal::F32(bits)) }
    }
    fn block(id: u32, insts: Vec<Inst>, term: Term) -> Block { Block { id, insts, term } }

    fn simple_fn() -> Function {
        Function {
            name: "main".into(),
            params: vec![Param { name: "e".into(), ty: SsaTy::Handle }],
            ret: SsaTy::Void,
            entry: 0,
            blocks: vec![block(
                0,
                vec![
                    const_f32(1, 0x3F80_0000),
                    Inst { dst: 2, ty: SsaTy::F32, kind: InstKind::F32Fma { a: 1, b: 1, c: 1 } },
                    Inst { dst: 3, ty: SsaTy::Void, kind: InstKind::Kill { handle: 0 } },
                ],
                Term::Ret(None),
            )],
        }
    }

    fn base_module() -> Module {
        Module {
            version: SSA_VERSION,
            entity_count: 1,
            tf_types: vec![SsaTy::F32, SsaTy::Handle],
            drawq_count: 1,
            functions: vec![simple_fn()],
        }
    }

    fn codes(m: &Module) -> Vec<&'static str> {
        verify(m).map(|_| Vec::new()).unwrap_or_else(|ds| ds.into_iter().map(|d| d.code).collect())
    }

    #[test]
    fn canon_f32_rules_hold() {
        assert_eq!(canon_f32_bits(0x8000_0000), 0);
        assert_eq!(canon_f32_bits(0x7FC0_0001), 0x7FC0_0000);
        assert_eq!(canon_f32_bits(0xFFC0_0000), 0x7FC0_0000);
        // -inf is not a NaN: preserved bit-exact
        assert_eq!(canon_f32_bits(0xFF80_0000), 0xFF80_0000);
        assert_eq!(canon_f32_bits(0x3F80_0000), 0x3F80_0000);
    }

    #[test]
    fn verifies_module_and_binary_json_roundtrip() {
        let m = base_module();
        let rep = verify(&m).expect("sample module verifies");
        assert_eq!(rep.functions, 1);
        assert_eq!(rep.insts, 3);
        let bin = encode_binary(&m);
        assert_eq!(&bin[0..4], b"LSSA");
        let m2 = decode_binary(&bin).expect("binary decode");
        assert_eq!(m, m2);
        assert_eq!(encode_binary(&m2), bin);
        let json = encode_json(&m);
        let m3 = decode_json(&json).expect("json decode");
        assert_eq!(m, m3);
        assert_eq!(encode_json(&m3), json);
    }

    #[test]
    fn rejects_bad_version() {
        let mut m = base_module();
        m.version = 2;
        assert!(codes(&m).contains(&E_VERSION));
        let mut b = encode_binary(&base_module());
        b[4] = 9; // version low byte
        let e = decode_binary(&b).unwrap_err();
        assert_eq!(e.code, E_VERSION);
    }

    #[test]
    fn rejects_duplicate_definition() {
        let mut m = base_module();
        m.functions[0].blocks[0].insts.push(const_i32(1, 7));
        assert!(codes(&m).contains(&E_DUP_REG));
    }

    #[test]
    fn rejects_undefined_register() {
        let mut m = base_module();
        m.functions[0].blocks[0].insts.push(Inst { dst: 9, ty: SsaTy::Bool, kind: InstKind::Cmp { op: CmpOp::Eq, lhs: 600, rhs: 1 } });
        assert!(codes(&m).contains(&E_UNDEF));
    }

    #[test]
    fn rejects_non_dominated_use() {
        let m = Module {
            version: SSA_VERSION,
            entity_count: 0,
            tf_types: vec![],
            drawq_count: 0,
            functions: vec![Function {
                name: "dom".into(),
                params: vec![],
                ret: SsaTy::Void,
                entry: 0,
                blocks: vec![
                    block(0, vec![const_i32(1, 0)], Term::CondBr { cond: 1, then_bb: 1, else_bb: 2 }),
                    // wrong: condition reg 1 is I32 not bool; use a bool const instead
                ],
            }],
        };
        // build a clean typed version with a bool condition
        let mut m2 = m;
        m2.functions[0].blocks[0].insts = vec![
            Inst { dst: 1, ty: SsaTy::Bool, kind: InstKind::Const(ConstVal::Bool(true)) },
            const_i32(5, 10),
        ];
        m2.functions[0].blocks[0].term = Term::CondBr { cond: 1, then_bb: 1, else_bb: 2 };
        m2.functions[0].blocks = vec![
            m2.functions[0].blocks[0].clone(),
            block(1, vec![Inst { dst: 9, ty: SsaTy::I32, kind: InstKind::IntBin { op: IntOp::Add, lhs: 5, rhs: 5 } }], Term::Br(3)),
            block(2, vec![Inst { dst: 10, ty: SsaTy::I32, kind: InstKind::IntBin { op: IntOp::Add, lhs: 5, rhs: 5 } }], Term::Br(3)),
            block(3, vec![Inst { dst: 11, ty: SsaTy::I32, kind: InstKind::IntBin { op: IntOp::Add, lhs: 9, rhs: 10 } }], Term::Ret(None)),
        ];
        // 10 is defined only in b2, used in b3: violates dominance
        let cs = codes(&m2);
        assert!(cs.contains(&E_DOMINANCE), "{:?}", cs);
    }

    #[test]
    fn rejects_type_mismatch() {
        let mut m = base_module();
        m.functions[0].blocks[0].insts.push(Inst { dst: 9, ty: SsaTy::I32, kind: InstKind::F32Bin { op: F32Op::Add, lhs: 1, rhs: 1 } });
        assert!(codes(&m).contains(&E_TYPE));
    }

    #[test]
    fn rejects_noncanonical_f32_constants_and_stores() {
        // -0.0 literal is not the canonF32 image
        let mut m = base_module();
        m.functions[0].blocks[0].insts.push(const_f32(9, 0x8000_0000));
        assert!(codes(&m).contains(&E_CANON_F32));
        // storing an uncanonicalized f32 arithmetic result violates store discipline
        let m2 = Module {
            version: SSA_VERSION,
            entity_count: 0,
            tf_types: vec![SsaTy::F32],
            drawq_count: 0,
            functions: vec![Function {
                name: "st".into(),
                params: vec![],
                ret: SsaTy::Void,
                entry: 0,
                blocks: vec![block(
                    0,
                    vec![
                        const_f32(1, 0x3F80_0000),
                        Inst { dst: 2, ty: SsaTy::F32, kind: InstKind::F32Bin { op: F32Op::Add, lhs: 1, rhs: 1 } },
                        Inst { dst: 3, ty: SsaTy::Void, kind: InstKind::GlobalStore { tf: 0, val: 2 } },
                    ],
                    Term::Ret(None),
                )],
            }],
        };
        let cs = codes(&m2);
        assert!(cs.contains(&E_CANON_F32), "{:?}", cs);
        // wrapping it in canon_f32 is accepted
        let mut m3 = m2.clone();
        m3.functions[0].blocks[0].insts.insert(2, Inst { dst: 7, ty: SsaTy::F32, kind: InstKind::CanonF32 { src: 2 } });
        m3.functions[0].blocks[0].insts[3] = Inst { dst: 3, ty: SsaTy::Void, kind: InstKind::GlobalStore { tf: 0, val: 7 } };
        assert!(verify(&m3).is_ok());
    }

    #[test]
    fn rejects_incomplete_or_misordered_phi() {
        let m = Module {
            version: SSA_VERSION,
            entity_count: 0,
            tf_types: vec![],
            drawq_count: 0,
            functions: vec![Function {
                name: "loop".into(),
                params: vec![],
                ret: SsaTy::Void,
                entry: 0,
                blocks: vec![
                    block(0, vec![], Term::Br(1)),
                    block(
                        1,
                        vec![
                            Inst { dst: 1, ty: SsaTy::I32, kind: InstKind::Phi { incoming: vec![(0, 9)] } },
                            const_i32(9, 1),
                            Inst { dst: 2, ty: SsaTy::Bool, kind: InstKind::Const(ConstVal::Bool(false)) },
                        ],
                        Term::CondBr { cond: 2, then_bb: 1, else_bb: 2 },
                    ),
                    block(2, vec![], Term::Ret(None)),
                ],
            }],
        };
        // Phi references reg 9 defined later in the same block and misses predecessor b2's incoming
        let cs = codes(&m);
        assert!(cs.contains(&E_PHI) || cs.contains(&E_DOMINANCE) || cs.contains(&E_UNINIT), "{:?}", cs);

        let m2 = Module {
            version: SSA_VERSION,
            entity_count: 0,
            tf_types: vec![],
            drawq_count: 0,
            functions: vec![Function {
                name: "misorder".into(),
                params: vec![],
                ret: SsaTy::Void,
                entry: 0,
                blocks: vec![block(
                    0,
                    vec![
                        Inst { dst: 1, ty: SsaTy::I32, kind: InstKind::Const(ConstVal::I32(0)) },
                        Inst { dst: 2, ty: SsaTy::I32, kind: InstKind::Phi { incoming: vec![] } },
                    ],
                    Term::Ret(None),
                )],
            }],
        };
        let cs2 = codes(&m2);
        assert!(cs2.contains(&E_PHI), "{:?}", cs2);
    }

    #[test]
    fn rejects_handle_type_and_bounds() {
        // field load with a non-handle base
        let mut m = Module {
            version: SSA_VERSION,
            entity_count: 1,
            tf_types: vec![SsaTy::F32],
            drawq_count: 0,
            functions: vec![Function {
                name: "h".into(),
                params: vec![],
                ret: SsaTy::Void,
                entry: 0,
                blocks: vec![block(
                    0,
                    vec![
                        const_f32(1, 0x3F80_0000),
                        Inst { dst: 2, ty: SsaTy::F32, kind: InstKind::FieldLoad { tf: 0, handle: 1 } },
                    ],
                    Term::Ret(None),
                )],
            }],
        };
        assert!(codes(&m).contains(&E_HANDLE_TYPE));
        // out-of-range handle constant (index >= HANDLE_SLOTS)
        let mut m2 = base_module();
        m2.functions[0].blocks[0].insts.push(Inst { dst: 9, ty: SsaTy::Handle, kind: InstKind::Const(ConstVal::Handle(pack_handle(0, HANDLE_SLOTS))) });
        assert!(codes(&m2).contains(&E_HANDLE_BOUNDS));
        // spawn of an entity beyond entity_count
        let mut m3 = base_module();
        m3.entity_count = 1;
        m3.functions[0].blocks[0].insts.push(Inst { dst: 10, ty: SsaTy::Handle, kind: InstKind::Spawn { entity: 7 } });
        assert!(codes(&m3).contains(&E_HANDLE_BOUNDS));
        // handle type mismatch on kill
        let mut m4 = base_module();
        m4.functions[0].blocks[0].insts.push(const_i32(11, 5));
        m4.functions[0].blocks[0].insts.push(Inst { dst: 12, ty: SsaTy::Void, kind: InstKind::Kill { handle: 11 } });
        assert!(codes(&m4).contains(&E_HANDLE_TYPE));
    }

    #[test]
    fn rejects_unbounded_arena_and_stack() {
        let m = Module {
            version: SSA_VERSION,
            entity_count: 0,
            tf_types: vec![],
            drawq_count: 0,
            functions: vec![Function {
                name: "a".into(),
                params: vec![],
                ret: SsaTy::Void,
                entry: 0,
                blocks: vec![block(
                    0,
                    vec![
                        Inst { dst: 1, ty: SsaTy::Handle, kind: InstKind::ArenaAlloc { bytes: ARENA_MAX_ALLOC + 1 } },
                        Inst { dst: 2, ty: SsaTy::Handle, kind: InstKind::ArenaAlloc { bytes: 64 } },
                        Inst { dst: 3, ty: SsaTy::F32, kind: InstKind::ArenaLoad { handle: 2, off: ARENA_MAX_ALLOC - 2 } },
                    ],
                    Term::Ret(None),
                )],
            }],
        };
        let cs = codes(&m);
        assert!(cs.contains(&E_ARENA), "{:?}", cs);

        let mut insts = vec![Inst { dst: 1, ty: SsaTy::Bool, kind: InstKind::Const(ConstVal::Bool(true)) }];
        for i in 2..(MAX_REGS_PER_FN + 2) {
            let prev = i - 1;
            insts.push(Inst { dst: i, ty: SsaTy::I32, kind: InstKind::Cast { src: prev } });
        }
        // also exercise the cast type rule with clean bool->i32? That would add E_TYPE but we only check E_STACK.
        let m2 = Module {
            version: SSA_VERSION,
            entity_count: 0,
            tf_types: vec![],
            drawq_count: 0,
            functions: vec![Function {
                name: "stack".into(),
                params: vec![],
                ret: SsaTy::Void,
                entry: 0,
                blocks: vec![block(0, insts, Term::Ret(None))],
            }],
        };
        let cs2 = codes(&m2);
        assert!(cs2.contains(&E_STACK), "{:?}", cs2);
    }

    #[test]
    fn rejects_bad_phi_completeness_and_block_targets() {
        let m = Module {
            version: SSA_VERSION,
            entity_count: 0,
            tf_types: vec![],
            drawq_count: 0,
            functions: vec![Function {
                name: "phi".into(),
                params: vec![],
                ret: SsaTy::Void,
                entry: 0,
                blocks: vec![
                    block(0, vec![Inst { dst: 1, ty: SsaTy::Bool, kind: InstKind::Const(ConstVal::Bool(true)) }], Term::CondBr { cond: 1, then_bb: 1, else_bb: 2 }),
                    block(1, vec![], Term::Br(3)),
                    block(2, vec![], Term::Br(3)),
                    block(3, vec![Inst { dst: 2, ty: SsaTy::I32, kind: InstKind::Phi { incoming: vec![(1, 5)] } }], Term::Ret(None)),
                ],
            }],
        };
        let cs = codes(&m);
        assert!(cs.contains(&E_UNINIT), "{:?}", cs);
        let mut m2 = m;
        m2.functions[0].blocks[1].term = Term::Br(99);
        assert!(codes(&m2).contains(&E_BLOCK));
    }

    #[test]
    fn rejects_call_arity_and_unknown_builtin() {
        let m = Module {
            version: SSA_VERSION,
            entity_count: 0,
            tf_types: vec![],
            drawq_count: 0,
            functions: vec![
                Function { name: "f".into(), params: vec![Param { name: "x".into(), ty: SsaTy::F32 }], ret: SsaTy::F32, entry: 0, blocks: vec![block(0, vec![], Term::Ret(None))] },
                Function {
                    name: "g".into(),
                    params: vec![],
                    ret: SsaTy::Void,
                    entry: 0,
                    blocks: vec![block(
                        0,
                        vec![
                            Inst { dst: 1, ty: SsaTy::F32, kind: InstKind::Call { fn_idx: 0, args: vec![] } },
                            Inst { dst: 2, ty: SsaTy::F32, kind: InstKind::Builtin { name: "nope".into(), args: vec![] } },
                        ],
                        Term::Ret(None),
                    )],
                },
            ],
        };
        let cs = codes(&m);
        assert!(cs.contains(&E_TYPE), "{:?}", cs);
        assert!(cs.contains(&E_UNKNOWN_BUILTIN), "{:?}", cs);
    }

    #[test]
    fn lowers_ts_and_lila_pair_to_identical_ssa_and_cart() {
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../demo/ssa");
        let ts_path = root.join("cart.ts");
        let lila_path = root.join("cart.lila");
        let ts_src = crate::front::load_source(&ts_path).expect("load ts");
        let lila_src = crate::front::load_source(&lila_path).expect("load lila");
        let (ts_prog, ts_atoms) = crate::front::lower::parse_lowered(&ts_src).expect("parse ts lowered");
        let (lila_prog, lila_atoms) = crate::front::lower::parse_lowered(&lila_src).expect("parse lila");
        let ts_mod = lower_program(&ts_prog, &ts_atoms).expect("lower ts");
        let lila_mod = lower_program(&lila_prog, &lila_atoms).expect("lower lila");
        verify(&ts_mod).expect("ts SSA verifies");
        verify(&lila_mod).expect("lila SSA verifies");
        assert_eq!(encode_binary(&ts_mod), encode_binary(&lila_mod), "binary SSA differs");
        assert_eq!(encode_json(&ts_mod), encode_json(&lila_mod), "json SSA differs");
        let ts_mod2 = decode_binary(&encode_binary(&ts_mod)).expect("decode bin");
        let ts_mod3 = decode_json(&encode_json(&ts_mod)).expect("decode json");
        assert_eq!(ts_mod, ts_mod2);
        assert_eq!(ts_mod, ts_mod3);
        let (ts_cart, _) = crate::compile_source(&ts_src, None, Some(root.to_str().unwrap()), None, None).expect("compile ts");
        let (lila_cart, _) = crate::compile_source(&lila_src, None, Some(root.to_str().unwrap()), None, None).expect("compile lila");
        assert_eq!(ts_cart, lila_cart, ".libyte bytes differ between .ts and .lila");
    }
}
