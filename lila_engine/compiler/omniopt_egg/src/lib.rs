//! In-process bridge to the existing OmniOpt EGGCORE sources.
//! The real files from tools/omniopt/soul/src are compiled unchanged; only
//! the job types are reduced to the subset EGGCORE/axioms/latency/vdpterm read.
#[path = "../../../tools/omniopt/soul/src/fxhash.rs"]
pub mod fxhash;
#[path = "../../../tools/omniopt/soul/src/wasmtime.rs"]
pub mod wasmtime;
pub mod job;
#[path = "../../../tools/omniopt/soul/src/axioms.rs"]
pub mod axioms;
#[path = "../../../tools/omniopt/soul/src/latency.rs"]
pub mod latency;
#[path = "../../../tools/omniopt/soul/src/vdpterm.rs"]
pub mod vdpterm;
#[path = "../../../tools/omniopt/soul/src/eggcore.rs"]
pub mod eggcore;
