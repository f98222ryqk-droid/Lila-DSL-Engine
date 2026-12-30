//! Slice E10.3b probe: range-narrowed Q32.32 storage planning.
//!
//! Run with no argument for the clean exactness/size/speed report. Run with
//! `bad-width` or `bad-pack` to plant a deliberate planner fault; each must
//! produce mismatches and exit non-zero.

use std::collections::HashMap;
use std::process::ExitCode;
use std::time::Instant;

use lilac::lila_ssa::{
    Block, ConstVal, Function, Inst, InstKind, IntOp, Module, Param, SsaTy, Term,
};
use lilac::opt::q32_storage::{
    interval_int_bin, plan_module, plan_module_with_initial, q32_div_ref, q32_mul_ref, Range,
    StorageWidth,
};

#[derive(Clone, Copy, PartialEq, Eq)]
enum Sab {
    None,
    BadWidth,
    BadPack,
}

impl Sab {
    fn name(self) -> &'static str {
        match self {
            Sab::None => "none",
            Sab::BadWidth => "bad-width",
            Sab::BadPack => "bad-pack",
        }
    }
}

#[derive(Default)]
struct Stats {
    checks: u64,
    mismatches: u64,
}

impl Stats {
    fn check(&mut self, ok: bool) {
        self.checks += 1;
        if !ok {
            self.mismatches += 1;
        }
    }
}

fn choose_width(r: Range, mode: Sab) -> StorageWidth {
    let w = StorageWidth::for_range(r);
    match mode {
        Sab::BadWidth => {
            let bits = match w.bits {
                16 => 8,
                32 => 16,
                64 => 32,
                _ => 8,
            };
            StorageWidth { bits, signed: w.signed }
        }
        _ => w,
    }
}

fn pack_value(v: i64, w: StorageWidth, mode: Sab) -> i64 {
    match mode {
        Sab::BadPack if w.signed && w.bits < 64 => {
            let mask = (1u64 << w.bits) - 1;
            ((v as u64) & mask) as i64
        }
        _ => w.pack(v),
    }
}

fn roundtrip(v: i64, w: StorageWidth, mode: Sab) -> bool {
    w.fits(v) && pack_value(v, w, mode) == v
}

fn any_narrower_fits(r: Range, bits: u8) -> bool {
    for b in [8u8, 16, 32] {
        if b >= bits {
            continue;
        }
        for signed in [false, true] {
            let w = StorageWidth { bits: b, signed };
            if w.fits(r.lo) && w.fits(r.hi) {
                return true;
            }
        }
    }
    false
}

fn qinst(dst: u32, v: i64) -> Inst {
    Inst { dst, ty: SsaTy::Q32_32, kind: InstKind::Const(ConstVal::Q32_32(v)) }
}

fn gstore(dst: u32, tf: u32, val: u32) -> Inst {
    Inst { dst, ty: SsaTy::Void, kind: InstKind::GlobalStore { tf, val } }
}

fn bin_inst(dst: u32, op: IntOp, lhs: u32, rhs: u32) -> Inst {
    Inst { dst, ty: SsaTy::Q32_32, kind: InstKind::IntBin { op, lhs, rhs } }
}

fn one_block_fn(name: &str, ret: SsaTy, insts: Vec<Inst>) -> Function {
    Function {
        name: name.to_string(),
        params: Vec::new(),
        ret,
        entry: 0,
        blocks: vec![Block { id: 0, insts, term: Term::Ret(None) }],
    }
}

fn check_width(stats: &mut Stats, range: Range, bits: u8, signed: bool, mode: Sab) {
    let w = choose_width(range, mode);
    let ok = w.bits == bits
        && w.signed == signed
        && roundtrip(range.lo, w, mode)
        && roundtrip(range.hi, w, mode);
    stats.check(ok);
}

fn check_reg(
    stats: &mut Stats,
    plan: &lilac::opt::q32_storage::Plan,
    func: usize,
    reg: u32,
    exp_range: Range,
    bits: u8,
    signed: bool,
    mode: Sab,
) {
    let Some(rp) = plan.reg(func, reg) else {
        stats.check(false);
        return;
    };
    stats.check(rp.range == exp_range);
    check_width(stats, rp.range, bits, signed, mode);
}

fn check_slot(
    stats: &mut Stats,
    plan: &lilac::opt::q32_storage::Plan,
    tf: u32,
    exp_range: Range,
    bits: u8,
    signed: bool,
    mode: Sab,
) {
    let Some(sp) = plan.slot(tf) else {
        stats.check(false);
        return;
    };
    stats.check(sp.range == exp_range);
    check_width(stats, sp.range, bits, signed, mode);
}

fn fixed_tests(stats: &mut Stats, mode: Sab) {
    // Module 1: constants, arithmetic, global and field stores.
    let mut insts: Vec<Inst> = Vec::new();
    for (dst, v) in [
        (0u32, 0i64),
        (1, 200),
        (2, -100),
        (3, -129),
        (4, 65535),
        (5, 65536),
        (6, 0x8000_0000),
        (7, 0x1_0000_0000),
        (8, -0x8000_0000),
        (9, i64::MAX),
        (10, i64::MIN),
        (11, 1 << 16),
        (12, 3 << 16),
    ] {
        insts.push(qinst(dst, v));
    }
    insts.push(bin_inst(13, IntOp::Add, 1, 1)); // 400
    insts.push(bin_inst(14, IntOp::Sub, 1, 4)); // -65335
    insts.push(bin_inst(15, IntOp::Mul, 11, 12)); // 3
    insts.push(bin_inst(16, IntOp::Div, 11, 7)); // 65536
    insts.push(bin_inst(17, IntOp::Add, 9, 0)); // i64::MAX
    insts.push(bin_inst(18, IntOp::And, 1, 1)); // full (unsupported op)
    insts.push(gstore(19, 0, 0));
    insts.push(gstore(20, 0, 1));
    insts.push(gstore(21, 1, 2));
    insts.push(gstore(22, 1, 3));
    insts.push(gstore(23, 2, 7));
    let f0 = one_block_fn("widths", SsaTy::Void, insts);

    let mut f1_insts = Vec::new();
    f1_insts.push(qinst(1, 200));
    f1_insts.push(Inst {
        dst: 2,
        ty: SsaTy::Void,
        kind: InstKind::FieldStore { tf: 4, handle: 0, val: 1 },
    });
    let f1 = Function {
        name: "field_store".to_string(),
        params: vec![Param { name: "h".to_string(), ty: SsaTy::Handle }],
        ret: SsaTy::Void,
        entry: 0,
        blocks: vec![Block { id: 0, insts: f1_insts, term: Term::Ret(None) }],
    };

    let mut m = Module::new();
    m.tf_types = vec![SsaTy::Q32_32; 5];
    m.functions = vec![f0, f1];
    let plan = plan_module(&m);

    let regs: [(u32, i64, i64, u8, bool); 19] = [
        (0, 0, 0, 8, false),
        (1, 200, 200, 8, false),
        (2, -100, -100, 8, true),
        (3, -129, -129, 16, true),
        (4, 65535, 65535, 16, false),
        (5, 65536, 65536, 32, false),
        (6, 0x8000_0000, 0x8000_0000, 32, false),
        (7, 0x1_0000_0000, 0x1_0000_0000, 64, false),
        (8, -0x8000_0000, -0x8000_0000, 32, true),
        (9, i64::MAX, i64::MAX, 64, false),
        (10, i64::MIN, i64::MIN, 64, true),
        (11, 1 << 16, 1 << 16, 32, false),
        (12, 3 << 16, 3 << 16, 32, false),
        (13, 400, 400, 16, false),
        (14, -65335, -65335, 32, true),
        (15, 3, 3, 8, false),
        (16, 65536, 65536, 32, false),
        (17, i64::MAX, i64::MAX, 64, false),
        (18, i64::MIN, i64::MAX, 64, true),
    ];
    for (reg, lo, hi, bits, signed) in regs {
        check_reg(stats, &plan, 0, reg, Range { lo, hi }, bits, signed, mode);
    }
    check_slot(stats, &plan, 0, Range { lo: 0, hi: 200 }, 8, false, mode);
    check_slot(stats, &plan, 1, Range { lo: -129, hi: 0 }, 16, true, mode);
    check_slot(stats, &plan, 2, Range { lo: 0, hi: 0x1_0000_0000 }, 64, false, mode);
    check_slot(stats, &plan, 3, Range { lo: 0, hi: 0 }, 8, false, mode);
    check_slot(stats, &plan, 4, Range { lo: 0, hi: 200 }, 8, false, mode);
    check_reg(stats, &plan, 1, 1, Range::point(200), 8, false, mode);

    // Explicit initial range overrides the zero default.
    let mut init = HashMap::new();
    init.insert(3u32, Range { lo: -5, hi: 5 });
    let pin = plan_module_with_initial(&m, &init);
    check_slot(stats, &pin, 3, Range { lo: -5, hi: 5 }, 8, true, mode);

    // Module 2: diamond Phi join.
    let mut phi = Module::new();
    phi.tf_types = vec![SsaTy::Q32_32];
    let b0 = Block {
        id: 0,
        insts: vec![Inst {
            dst: 0,
            ty: SsaTy::Bool,
            kind: InstKind::Const(ConstVal::Bool(true)),
        }],
        term: Term::CondBr { cond: 0, then_bb: 1, else_bb: 2 },
    };
    let b1 = Block {
        id: 1,
        insts: vec![qinst(1, 200)],
        term: Term::Br(3),
    };
    let b2 = Block {
        id: 2,
        insts: vec![qinst(2, -100)],
        term: Term::Br(3),
    };
    let b3 = Block {
        id: 3,
        insts: vec![
            Inst {
                dst: 3,
                ty: SsaTy::Q32_32,
                kind: InstKind::Phi { incoming: vec![(1, 1), (2, 2)] },
            },
            gstore(4, 0, 3),
        ],
        term: Term::Ret(None),
    };
    phi.functions = vec![Function {
        name: "diamond".to_string(),
        params: Vec::new(),
        ret: SsaTy::Void,
        entry: 0,
        blocks: vec![b0, b1, b2, b3],
    }];
    let pphi = plan_module(&phi);
    check_reg(stats, &pphi, 0, 3, Range { lo: -100, hi: 200 }, 16, true, mode);
    check_slot(stats, &pphi, 0, Range { lo: -100, hi: 200 }, 16, true, mode);

    // Module 3: a call conservatively widens every Q32.32 slot and Q32 result.
    let mut callm = Module::new();
    callm.tf_types = vec![SsaTy::Q32_32];
    let caller = one_block_fn(
        "caller",
        SsaTy::Void,
        vec![
            Inst {
                dst: 0,
                ty: SsaTy::Q32_32,
                kind: InstKind::Call { fn_idx: 1, args: vec![] },
            },
            gstore(1, 0, 0),
        ],
    );
    let callee = Function {
        name: "callee".to_string(),
        params: Vec::new(),
        ret: SsaTy::Q32_32,
        entry: 0,
        blocks: vec![Block {
            id: 0,
            insts: vec![qinst(0, 0)],
            term: Term::Ret(Some(0)),
        }],
    };
    callm.functions = vec![caller, callee];
    let pcall = plan_module(&callm);
    check_reg(stats, &pcall, 0, 0, Range::full(), 64, true, mode);
    check_slot(stats, &pcall, 0, Range::full(), 64, true, mode);
    check_reg(stats, &pcall, 1, 0, Range::point(0), 8, false, mode);

    // Module 4: storage feedback cannot settle -> widened to full.
    let mut loopm = Module::new();
    loopm.tf_types = vec![SsaTy::Q32_32];
    let lfn = one_block_fn(
        "feedback",
        SsaTy::Void,
        vec![
            qinst(0, 100),
            gstore(1, 0, 0),
            Inst {
                dst: 2,
                ty: SsaTy::Q32_32,
                kind: InstKind::GlobalLoad { tf: 0 },
            },
            qinst(3, 100),
            bin_inst(4, IntOp::Add, 2, 3),
            gstore(5, 0, 4),
        ],
    );
    loopm.functions = vec![lfn];
    let ploop = plan_module(&loopm);
    stats.check(!ploop.converged);
    check_slot(stats, &ploop, 0, Range::full(), 64, true, mode);
}

struct Rng(u64);

impl Rng {
    fn next_u64(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        self.0 = x;
        x.wrapping_mul(0x2545F4914F6CDD1D)
    }
    fn next_i64(&mut self) -> i64 {
        self.next_u64() as i64
    }
}

fn rand_range(rng: &mut Rng) -> Range {
    let mode = rng.next_u64() % 4;
    let a: i64 = match mode {
        0 => (rng.next_i64() % 301) as i64,
        1 => (rng.next_i64() % (1i64 << 31)) as i64,
        2 => (rng.next_i64() % (1i64 << 40)) as i64,
        _ => rng.next_i64(),
    };
    let b: i64 = match mode {
        0 => (rng.next_i64() % 301) as i64,
        1 => (rng.next_i64() % (1i64 << 31)) as i64,
        2 => (rng.next_i64() % (1i64 << 40)) as i64,
        _ => rng.next_i64(),
    };
    Range { lo: a.min(b), hi: a.max(b) }
}

fn random_tests(stats: &mut Stats, mode: Sab) {
    // 65,536 random ranges: width minimality and endpoint round trips.
    let seed = 0xE103B_5EED_0001u64;
    let mut rng = Rng(seed);
    for _ in 0..65_536 {
        let r = rand_range(&mut rng);
        let expected = StorageWidth::for_range(r);
        let w = choose_width(r, mode);
        let ok = w.bits == expected.bits
            && w.signed == expected.signed
            && roundtrip(r.lo, w, mode)
            && roundtrip(r.hi, w, mode)
            && if mode == Sab::None { !any_narrower_fits(r, w.bits) } else { true };
        stats.check(ok);
    }

    // 65,536 random interval-op samples (4 ops x 16,384), checked against the
    // exact saturating/RNE reference on 16 values per sample.
    let seed_ops = 0xE103B_5EED_0002u64;
    let mut rng = Rng(seed_ops);
    let ops = [IntOp::Add, IntOp::Sub, IntOp::Mul, IntOp::Div];
    for _ in 0..65_536 {
        let op = ops[(rng.next_u64() % 4) as usize];
        let a = rand_range(&mut rng);
        let b = rand_range(&mut rng);
        let out = interval_int_bin(op, a, b);
        let mut ok = true;
        for _ in 0..16 {
            let av = if rng.next_u64() & 1 == 0 {
                a.lo
            } else if rng.next_u64() & 1 == 0 {
                a.hi
            } else {
                let span = (a.hi as i128 - a.lo as i128) as u128;
                let off = if span == 0 { 0 } else { (rng.next_u64() as u128) % (span + 1) };
                (a.lo as i128 + off as i128) as i64
            };
            let bv = if rng.next_u64() & 1 == 0 {
                b.lo
            } else if rng.next_u64() & 1 == 0 {
                b.hi
            } else {
                let span = (b.hi as i128 - b.lo as i128) as u128;
                let off = if span == 0 { 0 } else { (rng.next_u64() as u128) % (span + 1) };
                (b.lo as i128 + off as i128) as i64
            };
            let r = match op {
                IntOp::Add => av.saturating_add(bv),
                IntOp::Sub => av.saturating_sub(bv),
                IntOp::Mul => q32_mul_ref(av, bv),
                IntOp::Div => q32_div_ref(av, bv),
                _ => unreachable!(),
            };
            if !out.contains(r) {
                ok = false;
                break;
            }
        }
        stats.check(ok);
    }

    // 256 random modules x 64 Q32.32 slots = 16,384 planned slots.
    let seed_plan = 0xE103B_5EED_0003u64;
    let mut rng = Rng(seed_plan);
    for _ in 0..256 {
        let mut values: Vec<i64> = Vec::with_capacity(64);
        let mut insts: Vec<Inst> = Vec::new();
        for i in 0..64u32 {
            let v = match rng.next_u64() % 5 {
                0 => (rng.next_i64() % 301) as i64,
                1 => (rng.next_i64() % (1i64 << 31)) as i64,
                2 => [0i64, 255, 256, 65535, 65536, 0x8000_0000, 0x1_0000_0000][
                    (rng.next_u64() % 7) as usize
                ],
                3 => [ -1i64, -128, -129, -32768, -32769, -0x8000_0000][
                    (rng.next_u64() % 6) as usize
                ],
                _ => rng.next_i64(),
            };
            values.push(v);
            insts.push(qinst(i * 2, v));
            insts.push(gstore(i * 2 + 1, i, i * 2));
        }
        let mut m = Module::new();
        m.tf_types = vec![SsaTy::Q32_32; 64];
        m.functions = vec![one_block_fn("randslots", SsaTy::Void, insts)];
        let plan = plan_module(&m);
        for (i, v) in values.iter().copied().enumerate() {
            let tf = i as u32;
            let range = Range { lo: v.min(0), hi: v.max(0) };
            let Some(sp) = plan.slot(tf) else {
                stats.check(false);
                continue;
            };
            let expected = StorageWidth::for_range(range);
            let w = choose_width(sp.range, mode);
            let ok = sp.range == range
                && w.bits == expected.bits
                && w.signed == expected.signed
                && roundtrip(0, w, mode)
                && roundtrip(v, w, mode)
                && if mode == Sab::None { !any_narrower_fits(range, w.bits) } else { true };
            stats.check(ok);
        }
    }
}

fn exhaustive_tests(stats: &mut Stats, mode: Sab) {
    // All signed 16-bit raw values and all unsigned 16-bit raw values.
    for v in -32768i64..=32767 {
        let r = Range::point(v);
        let expected = StorageWidth::for_range(r);
        let w = choose_width(r, mode);
        stats.check(
            w.bits == expected.bits
                && w.signed == expected.signed
                && w.bits <= 16
                && roundtrip(v, w, mode),
        );
    }
    for v in 0i64..=65535 {
        let r = Range::point(v);
        let expected = StorageWidth::for_range(r);
        let w = choose_width(r, mode);
        stats.check(
            w.bits == expected.bits
                && w.signed == expected.signed
                && w.bits <= 16
                && roundtrip(v, w, mode),
        );
    }
    // Every 8-bit interval (signed domain and unsigned domain) is minimal and
    // round trips both endpoints.
    for lo in -128i64..=127 {
        for hi in lo..=127 {
            let r = Range { lo, hi };
            let expected = StorageWidth::for_range(r);
            let w = choose_width(r, mode);
            stats.check(
                w.bits == expected.bits
                    && w.signed == expected.signed
                    && roundtrip(lo, w, mode)
                    && roundtrip(hi, w, mode)
                    && if mode == Sab::None { !any_narrower_fits(r, w.bits) } else { true },
            );
        }
    }
    for lo in 0i64..=255 {
        for hi in lo..=255 {
            let r = Range { lo, hi };
            let expected = StorageWidth::for_range(r);
            let w = choose_width(r, mode);
            stats.check(
                w.bits == expected.bits
                    && w.signed == expected.signed
                    && roundtrip(lo, w, mode)
                    && roundtrip(hi, w, mode)
                    && if mode == Sab::None { !any_narrower_fits(r, w.bits) } else { true },
            );
        }
    }
}

fn size_module(slots: u32) -> Module {
    let mut insts: Vec<Inst> = Vec::new();
    for i in 0..slots {
        let v = (i % 200) as i64;
        insts.push(qinst(i * 2, v));
        insts.push(gstore(i * 2 + 1, i, i * 2));
    }
    let mut m = Module::new();
    m.tf_types = vec![SsaTy::Q32_32; slots as usize];
    m.functions = vec![one_block_fn("size", SsaTy::Void, insts)];
    m
}

fn main() -> ExitCode {
    let mode = match std::env::args().nth(1).as_deref() {
        None => Sab::None,
        Some("bad-width") => Sab::BadWidth,
        Some("bad-pack") => Sab::BadPack,
        Some(other) => {
            eprintln!("unknown sabotage mode '{}'", other);
            return ExitCode::from(2);
        }
    };

    let mut fixed = Stats::default();
    fixed_tests(&mut fixed, mode);
    println!(
        "FIXED cases=4 checks={} mismatches={}",
        fixed.checks, fixed.mismatches
    );

    let mut random = Stats::default();
    random_tests(&mut random, mode);
    println!(
        "RANDOM seed=0xe103b5eed0001 range_count=65536 ops_count=65536 plan_modules=256 plan_slots=16384 checks={} mismatches={}",
        random.checks, random.mismatches
    );

    let mut exhaustive = Stats::default();
    exhaustive_tests(&mut exhaustive, mode);
    println!(
        "EXHAUSTIVE values_s16=65536 values_u16=65536 intervals_s8=32896 intervals_u8=32896 checks={} mismatches={}",
        exhaustive.checks, exhaustive.mismatches
    );

    // Size plan: 64 slots, each holding raw 0..199 in unsigned 8 bits.
    let sm = size_module(64);
    let sp = plan_module(&sm);
    println!(
        "SIZE slots=64 before_bytes={} after_bytes={} saved_bytes={}",
        sp.bytes_before(),
        sp.bytes_after(),
        sp.saved_bytes()
    );

    // Planner wall-clock cost on a 512-slot module, 21 runs (median + range).
    let bm = size_module(512);
    let mut times: Vec<u128> = Vec::with_capacity(21);
    for _ in 0..21 {
        let t0 = Instant::now();
        let p = plan_module(&bm);
        std::hint::black_box(p.slots.len());
        times.push(t0.elapsed().as_nanos());
    }
    times.sort_unstable();
    let median = times[times.len() / 2];
    let min = times[0];
    let max = times[times.len() - 1];
    let profile = if cfg!(debug_assertions) { "debug" } else { "release" };
    println!(
        "SPEED profile={} runs=21 slots=512 insts=1024 median_ns={} min_ns={} max_ns={}",
        profile, median, min, max
    );

    let total_mismatches = fixed.mismatches + random.mismatches + exhaustive.mismatches;
    let landed = total_mismatches > 0;
    if mode != Sab::None {
        println!(
            "SABOTAGE REPORT: mode={} landed={} mismatches={}",
            mode.name(),
            if landed { 1 } else { 0 },
            total_mismatches
        );
        if landed {
            println!("SABOTAGE landed: {}", mode.name());
            return ExitCode::from(1);
        }
        println!("SABOTAGE did not land: {}", mode.name());
        return ExitCode::from(2);
    }
    if landed {
        println!("E10.3B_FAIL mismatches={}", total_mismatches);
        return ExitCode::from(1);
    }
    println!("E10.3B_OK");
    ExitCode::SUCCESS
}
