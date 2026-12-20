//! Phase 0 — the divergence log: where the rules leave cost on the table.
//!
//! For every block the pipeline processes, record:
//!   * the original form's cost (10×latency + nodes)
//!   * the cost after Tier 1 (axiom saturation + extraction) — "the rules"
//!   * the cost after the full hybrid pipeline (all tiers) — "the search"
//!   * a trivial floor: every non-leaf root needs ≥ 1 op
//!
//! A block where search beats the rules is a RULE GAP (the research
//! agenda); a block where even the search sits far above the floor is a
//! SEARCH GAP. The ranked top of this list is printed in the stage log
//! and persisted as soul-divergence.json by the bridge.

use crate::job::GapRecord;

pub struct DivergenceLog {
    pub records: Vec<GapRecord>,
}

impl DivergenceLog {
    pub fn new() -> Self {
        DivergenceLog { records: Vec::new() }
    }

    pub fn record(
        &mut self,
        function: &str,
        label: &str,
        width: u32,
        roots: u32,
        original_cost: u32,
        axiom_cost: u32,
        search_cost: u32,
        winner: &str,
    ) {
        // trivial floor: each non-leaf root costs ≥ 1 op → cost10 ≥ 10×n
        // (leaf roots cost 0; the bound is loose but sound)
        self.records.push(GapRecord {
            function: function.to_string(),
            label: label.to_string(),
            width,
            roots,
            original_cost,
            axiom_cost,
            search_cost,
            floor_cost: 10 * roots, // lower bound; roots are all non-leaf here
            winner: winner.to_string(),
        });
    }

    /// ranked worst-first: rule gaps (search < axiom) dominate, then the
    /// absolute distance of the best form from the floor
    pub fn ranked(&self) -> Vec<GapRecord> {
        let mut v = self.records.clone();
        v.sort_by(|a, b| {
            let gap_a = a.axiom_cost.saturating_sub(a.search_cost);
            let gap_b = b.axiom_cost.saturating_sub(b.search_cost);
            gap_b.cmp(&gap_a)
                .then_with(|| b.search_cost.saturating_sub(b.floor_cost).cmp(&a.search_cost.saturating_sub(a.floor_cost)))
                .then_with(|| a.function.cmp(&b.function).then_with(|| a.label.cmp(&b.label)))
        });
        v.truncate(20);
        v
    }

    /// one-line human summary per record
    pub fn summary_lines(&self) -> Vec<String> {
        self.ranked()
            .iter()
            .map(|g| {
                let rule_gap = g.axiom_cost.saturating_sub(g.search_cost);
                format!(
                    "{}:{} w{} — orig {} → rules {} → search {} (floor {}; rule-gap {})",
                    g.function, g.label, g.width, g.original_cost, g.axiom_cost, g.search_cost, g.floor_cost, rule_gap
                )
            })
            .collect()
    }

    /// v2.32 — the output-side adapter: rebuild a ranking view over the
    /// records a finished SoulOutput carries (the same summary_lines
    /// authority, so the human proof and the persisted JSON always tell
    /// the same story)
    pub fn summary_of(records: &[GapRecord]) -> Vec<String> {
        DivergenceLog {
            records: records.to_vec(),
        }
        .summary_lines()
    }
}
