//! OmniMath·eval — the evaluators (the Rust port of `codegen.py`).
//!
//! Python compiles the AST into Python closures calling the FAST f32 ops;
//! the Rust port evaluates the AST directly with the same fast ops (the
//! gate test proves fast ≡ exact, so a tree-walk is the same engine, one
//! indirection less).  The EXACT tree-walker is the reference used by the
//! test suite's cross-checks — no theorem trusted.

use super::ast::*;
use super::big::Frac;
use super::f32 as F;
use super::ast::Let;
use std::collections::HashMap;

pub type Env = HashMap<String, f64>;

/// fast evaluation of one expression in env
pub fn eval_fast(n: &Node, env: &Env) -> f64 {
    match n {
        Node::Const(bits) => f32::from_bits(*bits) as f64,
        Node::Var(name) => *env
            .get(name)
            .unwrap_or_else(|| panic!("unbound var {name:?} in fast eval")),
        Node::Bin(op, a, b) => {
            let (a, b) = (eval_fast(a, env), eval_fast(b, env));
            match op {
                BinOp::Add => F::add(a, b),
                BinOp::Sub => F::sub(a, b),
                BinOp::Mul => F::mul(a, b),
                BinOp::Div => F::div(a, b),
                BinOp::Min => F::amin(a, b),
                BinOp::Max => F::amax(a, b),
                BinOp::Copysign => F::copysign(a, b),
            }
        }
        Node::Un(op, a) => {
            let a = eval_fast(a, env);
            match op {
                UnOp::Sqrt => F::sqrt(a),
                UnOp::Abs => a.abs(),
                UnOp::Neg => -a,
            }
        }
        Node::Cmp(op, a, b) => {
            let (a, b) = (eval_fast(a, env), eval_fast(b, env));
            let r = match op {
                CmpOp::Lt => a < b,
                CmpOp::Le => a <= b,
                CmpOp::Gt => a > b,
                CmpOp::Ge => a >= b,
                CmpOp::Eq => a == b,
                CmpOp::Ne => a != b,
            };
            if r {
                1.0
            } else {
                0.0
            }
        }
        Node::And(a, b) => {
            let (a, b) = (eval_fast(a, env), eval_fast(b, env));
            // Python truthiness: NaN is truthy; 0.0 falsy
            let ta = !(a == 0.0);
            let tb = !(b == 0.0);
            if ta && tb {
                1.0
            } else {
                0.0
            }
        }
        Node::Or(a, b) => {
            let (a, b) = (eval_fast(a, env), eval_fast(b, env));
            if !(a == 0.0) || !(b == 0.0) {
                1.0
            } else {
                0.0
            }
        }
        Node::Sel(c, t, e) => {
            let c = eval_fast(c, env);
            if c == 0.0 {
                eval_fast(e, env)
            } else {
                eval_fast(t, env)
            }
        }
        Node::Fma(x, y, z) => F::fma(eval_fast(x, env), eval_fast(y, env), eval_fast(z, env)),
    }
}

/// exact (Fraction) evaluation of one expression — the reference
pub fn eval_exact(n: &Node, env: &Env) -> f64 {
    match n {
        Node::Const(bits) => f32::from_bits(*bits) as f64,
        Node::Var(name) => *env
            .get(name)
            .unwrap_or_else(|| panic!("unbound var {name:?} in exact eval")),
        Node::Bin(op, a, b) => {
            let (a, b) = (eval_exact(a, env), eval_exact(b, env));
            match op {
                BinOp::Add => F::xadd(a, b),
                BinOp::Sub => F::xsub(a, b),
                BinOp::Mul => F::xmul(a, b),
                BinOp::Div => F::xdiv(a, b),
                BinOp::Min => F::xmin(a, b),
                BinOp::Max => F::xmax(a, b),
                BinOp::Copysign => F::xcopysign(a, b),
            }
        }
        Node::Un(op, a) => {
            let a = eval_exact(a, env);
            match op {
                UnOp::Sqrt => F::xsqrt(a),
                UnOp::Abs => F::xabs(a),
                UnOp::Neg => F::xneg(a),
            }
        }
        Node::Cmp(op, a, b) => {
            let (a, b) = (eval_exact(a, env), eval_exact(b, env));
            let r = match op {
                CmpOp::Lt => a < b,
                CmpOp::Le => a <= b,
                CmpOp::Gt => a > b,
                CmpOp::Ge => a >= b,
                CmpOp::Eq => a == b,
                CmpOp::Ne => a != b,
            };
            if r {
                1.0
            } else {
                0.0
            }
        }
        Node::And(a, b) => {
            let (a, b) = (eval_exact(a, env), eval_exact(b, env));
            let r = (!(a == 0.0)) && (!(b == 0.0));
            r as i32 as f64
        }
        Node::Or(a, b) => {
            let (a, b) = (eval_exact(a, env), eval_exact(b, env));
            let r = (!(a == 0.0)) || (!(b == 0.0));
            r as i32 as f64
        }
        Node::Sel(c, t, e) => {
            let c = eval_exact(c, env);
            if c == 0.0 {
                eval_exact(e, env)
            } else {
                eval_exact(t, env)
            }
        }
        Node::Fma(x, y, z) => {
            let (x, y, z) = (
                eval_exact(x, env),
                eval_exact(y, env),
                eval_exact(z, env),
            );
            F::round_f32(
                &F::frac_of(x).mul(&F::frac_of(y)).add(&F::frac_of(z)),
            )
        }
    }
}

/// flat program → value (env supplies every free var); lets evaluate into
/// the env in order, then the ret (Python compile_program's semantics)
pub fn eval_program(p: &Program, env: &Env) -> f64 {
    let mut env = env.clone();
    for l in &p.lets {
        let v = eval_fast(&l.expr, &env);
        env.insert(l.name.clone(), v);
    }
    eval_fast(&p.ret, &env)
}

/// staged evaluation: prep writes into the frame env, the pixel inputs
/// merge, pixel lets write, kernel lets evaluate in the merged env, ret
/// (Python compile_staged's fn(frame_env, pixel_env) semantics)
pub fn eval_staged(
    prep: &[Let],
    pixel: &[Let],
    kernel: &[Let],
    ret: &Node,
    frame_env: &Env,
    pixel_env: &Env,
) -> f64 {
    let mut env: Env = frame_env.clone();
    for l in prep {
        let v = eval_fast(&l.expr, &env);
        env.insert(l.name.clone(), v);
    }
    for (k, v) in pixel_env {
        env.insert(k.clone(), *v);
    }
    for l in pixel {
        let v = eval_fast(&l.expr, &env);
        env.insert(l.name.clone(), v);
    }
    for l in kernel {
        let v = eval_fast(&l.expr, &env);
        env.insert(l.name.clone(), v);
    }
    eval_fast(ret, &env)
}

/// flatten lets into the env so eval_exact can walk the ret alone
/// (Python verify._inline)
pub fn inline_program(p: &Program, env: &Env) -> Env {
    let mut env = env.clone();
    for l in &p.lets {
        let v = eval_exact(&l.expr, &env);
        env.insert(l.name.clone(), v);
    }
    env
}

/// exact evaluation of a STAGED program (Python verify._eval_staged_exact)
pub fn eval_staged_exact(
    prep: &[Let],
    pixel: &[Let],
    kernel: &[Let],
    ret: &Node,
    frame_env: &Env,
    pixel_env: &Env,
) -> f64 {
    let mut env: Env = frame_env.clone();
    for l in prep {
        let v = eval_exact(&l.expr, &env);
        env.insert(l.name.clone(), v);
    }
    for (k, v) in pixel_env {
        env.insert(k.clone(), *v);
    }
    for l in pixel {
        let v = eval_exact(&l.expr, &env);
        env.insert(l.name.clone(), v);
    }
    for l in kernel {
        let v = eval_exact(&l.expr, &env);
        env.insert(l.name.clone(), v);
    }
    eval_exact(ret, &env)
}

/// the exact f32 value as a rational (re-exported for gates)
pub fn frac(v: f64) -> Frac {
    F::frac_of(v)
}
