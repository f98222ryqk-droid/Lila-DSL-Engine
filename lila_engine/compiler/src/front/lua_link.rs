//! Slice A7 — link pure scalar Lua helpers into a LILA root.
//!
//! `include "helper.lua"` in a `.lila` root compiles the Lua file through the
//! Lua front end (the same parser/types/SSA lowering D2a uses) and appends a
//! LILA declaration for each non-lifecycle Lua function. After the LILA root
//! is lowered to SSA, this pass replaces each stub body with the verified Lua
//! SSA body, keeping the root's function index so every LILA call resolves.
//!
//! The supported subset is deliberately loud: scalar f32/bool helpers with
//! arithmetic, comparisons, casts, phis, calls between imported helpers, and
//! Lua `print` builtins. Module globals, tables, strings, closures, entity
//! ops, and other host calls are rejected with `E_A7_LUA_LINK` until a later
//! slice gives them an explicit cross-language state model.

use crate::include::LuaImport;
use crate::lila_ssa::{Function, InstKind, Module, SsaTy};

fn err(msg: impl Into<String>) -> String {
    format!("error[E_A7_LUA_LINK]: {}", msg.into())
}

fn same_sig(root: &Function, lua: &Function) -> bool {
    root.ret == lua.ret
        && root.params.len() == lua.params.len()
        && root.params.iter().zip(lua.params.iter()).all(|(a, b)| a.ty == b.ty)
}

pub fn apply_lua_imports(module: &mut Module, imports: &[LuaImport]) -> Result<(), String> {
    for imp in imports {
        let mut callable: Vec<(usize, String, usize)> = Vec::new();
        for (li, lf) in imp.module.functions.iter().enumerate() {
            if lf.name == "init" || lf.name == "update" || lf.name.starts_with("__") {
                continue;
            }
            let ri = module
                .functions
                .iter()
                .position(|rf| rf.name == lf.name)
                .ok_or_else(|| err(format!(
                    "{}: Lua function '{}' has no LILA stub in the root (internal link error)",
                    imp.path, lf.name
                )))?;
            if !same_sig(&module.functions[ri], lf) {
                return Err(err(format!(
                    "{}: Lua function '{}' signature disagrees with its LILA stub",
                    imp.path, lf.name
                )));
            }
            callable.push((li, lf.name.clone(), ri));
        }

        let find_root = |lua_idx: usize| -> Option<usize> {
            callable.iter().find(|(li, _, _)| *li == lua_idx).map(|(_, _, ri)| *ri)
        };

        for (li, name, ri) in &callable {
            let lf = &imp.module.functions[*li];
            let mut body = lf.clone();
            body.name = module.functions[*ri].name.clone();
            body.params = module.functions[*ri].params.clone();
            for b in &mut body.blocks {
                for inst in &mut b.insts {
                    match &mut inst.kind {
                        InstKind::Const(_)
                        | InstKind::F32Bin { .. }
                        | InstKind::F32Fma { .. }
                        | InstKind::CanonF32 { .. }
                        | InstKind::IntBin { .. }
                        | InstKind::Cmp { .. }
                        | InstKind::BoolBin { .. }
                        | InstKind::Cast { .. }
                        | InstKind::Phi { .. } => {}
                        InstKind::Builtin { name: bn, .. } => {
                            if !matches!(
                                bn.as_str(),
                                "lua_print_num" | "lua_print_bool" | "lua_print_value" | "lua_print_nl"
                            ) {
                                return Err(err(format!(
                                    "{}: Lua function '{}' uses builtin '{}' — the A7 link supports only pure scalar ops and print",
                                    imp.path, name, bn
                                )));
                            }
                        }
                        InstKind::Call { fn_idx, .. } => {
                            let target = *fn_idx as usize;
                            let mapped = find_root(target).ok_or_else(|| {
                                err(format!(
                                    "{}: Lua function '{}' calls Lua function '{}' which is not imported (lifecycle/unknown targets are not linked)",
                                    imp.path,
                                    name,
                                    imp.module
                                        .functions
                                        .get(target)
                                        .map(|f| f.name.as_str())
                                        .unwrap_or("<out-of-range>")
                                ))
                            })?;
                            *fn_idx = mapped as u32;
                        }
                        other => {
                            return Err(err(format!(
                                "{}: Lua function '{}' uses unsupported cross-language state op {:?}; only pure scalar f32/bool helpers are linked in A7",
                                imp.path, name, other
                            )));
                        }
                    }
                }
            }
            module.functions[*ri] = body;
        }
    }
    Ok(())
}

/// Keep the scalar subset explicit for callers/tests.
pub fn supported_param(t: SsaTy) -> bool {
    matches!(t, SsaTy::F32 | SsaTy::Bool)
}
