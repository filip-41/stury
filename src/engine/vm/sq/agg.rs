//! Aggregates, approximate sketches, `std/stats` kernels, sorting, grouping, and data wrangling
//! builtins for `EvalDialect::Sq`.

use alloc::string::String;
use alloc::{vec, vec::Vec};
use core::cmp::Ordering;

use crate::engine::sketches::{DdSketch, KllSketch, UltraLogLog};
use crate::engine::stdlib::stats;
use crate::host::CancelToken;
use crate::ir::{Op, SqSpecs};
use crate::model::columnar::hash::{hash_bytes, mix64};
use crate::model::columnar::{
    ScalarValue, TimeUnit, VariantRef, decode_variant_framed, timestamp_to_nanos,
};

use super::super::jq::{EvalLimits, MAX_FLATTEN_ELEMS, cmp_jq_checked, jq_equal, type_name_of};
use super::super::jq_exec::JqRuntimeHooks;
use super::super::store::{MAX_JSON_DEPTH, VmStore};
use super::super::value::{ArenaSlotKind as ASK, ValueHandle as VH, ValueTag as VT};
use super::{
    Cx, SqBuiltinOut, SqEvalHost, as_f64, as_i64, check_sq_mem, eval_host, find_entry, make_obj,
    obj, raw_f64, sq_cmp_sort, unwrap_val, upsert_entry, vh_display, vh_obj_get, vh_str, vh_to_arr,
    vh_to_obj,
};

struct AggBudget<'a> {
    work: u64,
    max_steps: u64,
    cancel: Option<&'a dyn CancelToken>,
}

impl<'a> AggBudget<'a> {
    fn new(hooks: &'a JqRuntimeHooks<'_>, limits: EvalLimits<'a>) -> Self {
        let max_steps =
            eval_host(hooks).map_or(super::super::DEFAULT_MAX_STEPS, SqEvalHost::max_steps);
        Self {
            work: 0,
            max_steps,
            cancel: limits.cancel.or(hooks.cancel),
        }
    }

    #[inline]
    fn tick(&mut self, n: u64) -> Result<(), String> {
        self.work = self.work.saturating_add(n);
        if self.work > self.max_steps {
            return Err(String::from("step budget exceeded"));
        }
        if (self.work & 63) == 0 && self.cancel.is_some_and(CancelToken::is_cancelled) {
            return Err(String::from("cancelled"));
        }
        Ok(())
    }
}

struct HashValSet {
    vals: Vec<VH>,
    index: Vec<Vec<usize>>,
    mask: usize,
}

impl HashValSet {
    fn with_capacity(est: usize) -> Self {
        let nbuckets = est.next_power_of_two().max(16);
        Self {
            vals: Vec::new(),
            index: vec![Vec::new(); nbuckets],
            mask: nbuckets - 1,
        }
    }

    fn contains(
        &self,
        val: VH,
        st: &mut VmStore<'_>,
        budget: &mut AggBudget<'_>,
    ) -> Result<bool, String> {
        let slot = (hash_single_key(val, st) as usize) & self.mask;
        for &idx in &self.index[slot] {
            budget.tick(1)?;
            if sq_group_key_eq(self.vals[idx], val, st, budget.cancel)? {
                return Ok(true);
            }
        }
        Ok(false)
    }

    fn insert(
        &mut self,
        val: VH,
        st: &mut VmStore<'_>,
        budget: &mut AggBudget<'_>,
    ) -> Result<bool, String> {
        let slot = (hash_single_key(val, st) as usize) & self.mask;
        for &idx in &self.index[slot] {
            budget.tick(1)?;
            if sq_group_key_eq(self.vals[idx], val, st, budget.cancel)? {
                return Ok(false);
            }
        }
        let pos = self.vals.len();
        self.vals.push(val);
        self.index[slot].push(pos);
        Ok(true)
    }
}

pub(super) fn eval_agg_builtin(
    id: u16,
    c: &mut Cx<'_, '_>,
    hooks: &JqRuntimeHooks<'_>,
    limits: EvalLimits<'_>,
) -> Result<SqBuiltinOut, String> {
    let one = |v: VH| Ok(SqBuiltinOut::One(v));
    let is_nullish = |u: VH| matches!(u.tag(), VT::Null | VT::Absent);
    match id {
        Op::SQ_BI_COUNT => one(VH::from_i64(c.arr(0)?.len() as i64)),
        Op::SQ_BI_COUNT_DISTINCT | Op::SQ_BI_DISTINCT | Op::SQ_BI_DEDUP => {
            let drop_null = id == Op::SQ_BI_COUNT_DISTINCT;
            let items = c.arr(0)?;
            let mut budget = AggBudget::new(hooks, limits);
            let mut set = HashValSet::with_capacity(items.len());
            for it in items {
                budget.tick(1)?;
                let u = if drop_null { unwrap_val(it, c.st) } else { it };
                if !drop_null || !is_nullish(u) {
                    set.insert(u, c.st, &mut budget)?;
                }
            }
            if drop_null {
                one(VH::from_i64(set.vals.len() as i64))
            } else {
                c.ao(set.vals)
            }
        }
        Op::SQ_BI_APPROX_COUNT_DISTINCT => {
            let mut ull = UltraLogLog::default();
            for it in c.arr(0)? {
                let u = unwrap_val(it, c.st);
                if !is_nullish(u) {
                    let disc: u8 = match u.tag() {
                        VT::Bool => 1,
                        VT::Int
                        | VT::UInt
                        | VT::Float
                        | VT::Decimal64
                        | VT::ArenaDecimal128
                        | VT::ArenaBigInt => 2,
                        VT::StrInline | VT::StrSpan => 3,
                        VT::BytesInline | VT::BytesSpan => 4,
                        VT::Date32 => 5,
                        VT::Timestamp64 => 6,
                        _ => 7,
                    };
                    let disp = vh_display(u, c.st)?;
                    let mut keyed = Vec::with_capacity(1 + disp.len());
                    keyed.push(disc);
                    keyed.extend_from_slice(disp.as_bytes());
                    ull.insert_hash(hash_bytes(&keyed, 0x9e37_79b9_7f4a_7c15));
                }
            }
            one(VH::from_i64(ull.estimate_i64()))
        }
        Op::SQ_BI_APPROX_MEDIAN | Op::SQ_BI_APPROX_QUANTILE => {
            let q = if id == Op::SQ_BI_APPROX_MEDIAN {
                0.5
            } else {
                c.f(1)?
            };
            let mut kll = KllSketch::new(200, 0x243f_6a88_85a3_08d3);
            c.nums(0)?
                .into_iter()
                .for_each(|f| kll.update(ScalarValue::Float64(f)));
            one(kll.quantile(q).map_or(VH::NULL, |sv| c.st.from_scalar(&sv)))
        }
        Op::SQ_BI_APPROX_QUANTILE_REL => {
            let (nums, q, alpha) = (c.nums(0)?, c.f(1)?, c.f(2)?);
            if alpha <= 0.0 {
                return Err(String::from("alpha must be > 0"));
            }
            let mut dd = DdSketch::new(alpha);
            nums.into_iter().for_each(|f| dd.update(f));
            one(dd.quantile(q).map_or(VH::NULL, VH::from_f64))
        }
        Op::SQ_BI_SUM => {
            let (mut all_int, mut isum, mut fsum, mut any) = (true, 0i128, 0.0f64, false);
            for it in c.arr(0)? {
                let u = unwrap_val(it, c.st);
                if is_nullish(u) {
                    continue;
                }
                any = true;
                if let Some(i) = as_i64(u, c.st) {
                    (isum, fsum) = (isum + i128::from(i), fsum + i as f64);
                } else if let Some(f) = raw_f64(u, c.st) {
                    (all_int, fsum) = (false, fsum + f);
                } else {
                    return Err(alloc::format!(
                        "sum() expects numbers, got {}",
                        type_name_of(u, c.st)
                    ));
                }
            }
            one(if !any {
                VH::NULL
            } else if all_int && let Ok(i) = i64::try_from(isum) {
                VH::from_i64(i)
            } else {
                VH::from_f64(fsum)
            })
        }
        Op::SQ_BI_MIN | Op::SQ_BI_MAX => {
            let want = if id == Op::SQ_BI_MIN {
                Ordering::Less
            } else {
                Ordering::Greater
            };
            let mut best = None;
            for it in c.arr(0)? {
                let u = unwrap_val(it, c.st);
                if !is_nullish(u)
                    && best.is_none_or(|cur| {
                        cmp_jq_checked(u, unwrap_val(cur, c.st), c.st, None) == Ok(want)
                    })
                {
                    best = Some(it);
                }
            }
            one(best.unwrap_or(VH::NULL))
        }
        Op::SQ_BI_FIRST | Op::SQ_BI_LAST => {
            let mut it = c.arr(0)?.into_iter();
            one(if id == Op::SQ_BI_FIRST {
                it.next()
            } else {
                it.next_back()
            }
            .unwrap_or(VH::ABSENT))
        }
        Op::SQ_BI_COLLECT => {
            let xs = c.arr(0)?;
            c.ao(xs)
        }
        Op::SQ_BI_ANY | Op::SQ_BI_ALL => {
            let is_any = id == Op::SQ_BI_ANY;
            for it in c.arr(0)? {
                let u = unwrap_val(it, c.st);
                let b = match u.tag() {
                    VT::Bool => u.as_bool().unwrap_or(false),
                    VT::Null | VT::Absent => false,
                    _ => return Err(String::from("any()/all() require boolean elements")),
                };
                if is_any == b {
                    return one(VH::from_bool(is_any));
                }
            }
            one(VH::from_bool(!is_any))
        }
        Op::SQ_BI_SORT => {
            let mut items = c.arr(0)?;
            let u1 = c.u(1);
            let desc = u1.as_bool() == Some(true)
                || c.st
                    .str_ref(&u1)
                    .is_some_and(|s| matches!(s, "desc" | "descending"));
            items.sort_by(|&a, &b| sq_cmp_sort(a, b, desc, None, c.st));
            c.ao(items)
        }
        Op::SQ_BI_REVERSE => {
            let u = c.u(0);
            if let Some(s) = c.st.str_ref(&u) {
                let rev: String = s.chars().rev().collect();
                return c.so(rev.as_bytes());
            }
            let mut xs = vh_to_arr(u, c.st)?;
            xs.reverse();
            c.ao(xs)
        }
        Op::SQ_BI_FLATTEN => {
            let (items, d) = (c.arr(0)?, c.i(1).map_or(usize::MAX, |n| n.max(0) as usize));
            let mut out = Vec::new();
            flatten_vh(items, d, c.st, limits, &mut out)?;
            c.ao(out)
        }
        Op::SQ_BI_CHUNK | Op::SQ_BI_WINDOWS => {
            let (items, sz) = (c.arr(0)?, c.i(1).unwrap_or(0));
            if sz <= 0 {
                return Err(alloc::format!("{} size must be > 0", c.name));
            }
            let w = sz as usize;
            let cancel = limits.cancel.or(hooks.cancel);
            if id == Op::SQ_BI_WINDOWS {
                if w > items.len() {
                    return c.ao(Vec::new());
                }
                let n_win = items.len() - w + 1;
                let est_bytes = n_win
                    .saturating_mul(w)
                    .saturating_add(n_win)
                    .saturating_mul(core::mem::size_of::<VH>());
                if limits.max_mem_bytes > 0
                    && c.st.estimated_owned_bytes().saturating_add(est_bytes) > limits.max_mem_bytes
                {
                    return Err(String::from("windows() exceeds memory limit"));
                }
                let mut out = Vec::with_capacity(n_win);
                for (i, ch) in items.windows(w).enumerate() {
                    if (i & 63) == 0 {
                        if cancel.is_some_and(CancelToken::is_cancelled) {
                            return Err(String::from("cancelled"));
                        }
                        check_sq_mem(c.st, limits, "windows() exceeds memory limit")?;
                    }
                    out.push(c.st.alloc_array(ch.to_vec()));
                }
                check_sq_mem(c.st, limits, "windows() exceeds memory limit")?;
                return c.ao(out);
            }
            let mut out = Vec::with_capacity(items.len().div_ceil(w));
            for (i, ch) in items.chunks(w).enumerate() {
                if (i & 63) == 0 {
                    if cancel.is_some_and(CancelToken::is_cancelled) {
                        return Err(String::from("cancelled"));
                    }
                    check_sq_mem(c.st, limits, "chunk() exceeds memory limit")?;
                }
                out.push(c.st.alloc_array(ch.to_vec()));
            }
            c.ao(out)
        }
        Op::SQ_BI_ZIP => {
            let seqs: Vec<Vec<VH>> = c
                .args
                .iter()
                .map(|&a| vh_to_arr(a, c.st))
                .collect::<Result<_, _>>()?;
            let n = seqs.iter().map(Vec::len).min().unwrap_or(0);
            Ok(SqBuiltinOut::Stream(
                (0..n)
                    .map(|i| c.st.alloc_array(seqs.iter().map(|s| s[i]).collect()))
                    .collect(),
            ))
        }
        Op::SQ_BI_UNION | Op::SQ_BI_INTERSECT | Op::SQ_BI_EXCEPT => {
            let (a, b) = (c.arr(0)?, c.arr(1)?);
            let mut budget = AggBudget::new(hooks, limits);
            if id == Op::SQ_BI_UNION {
                let mut out = HashValSet::with_capacity(a.len().saturating_add(b.len()));
                for x in a.into_iter().chain(b) {
                    budget.tick(1)?;
                    out.insert(x, c.st, &mut budget)?;
                }
                return c.ao(out.vals);
            }
            let mut b_set = HashValSet::with_capacity(b.len());
            for y in b {
                budget.tick(1)?;
                b_set.insert(y, c.st, &mut budget)?;
            }
            let want_in_b = id == Op::SQ_BI_INTERSECT;
            let mut out = HashValSet::with_capacity(a.len());
            for x in a {
                budget.tick(1)?;
                if b_set.contains(x, c.st, &mut budget)? == want_in_b {
                    out.insert(x, c.st, &mut budget)?;
                }
            }
            c.ao(out.vals)
        }
        Op::SQ_BI_FROM_MEMBERS => {
            let mut es = Vec::new();
            for it in c.arr(0)? {
                let k = vh_obj_get(it, "key", c.st)
                    .ok_or_else(|| String::from("from_members record has no 'key'"))?;
                let ks = vh_str(k, c.st)
                    .ok_or_else(|| String::from("from_members key must be a string"))?;
                let v = vh_obj_get(it, "value", c.st).unwrap_or(VH::ABSENT);
                if v.tag() != VT::Absent {
                    upsert_entry(&mut es, ks, v);
                }
            }
            c.oo(es)
        }
        Op::SQ_BI_FILL_FORWARD | Op::SQ_BI_FILL_BACKWARD => {
            let items = c.arr(0)?;
            let (mut out, mut last, fwd) = (
                vec![VH::NULL; items.len()],
                VH::NULL,
                id == Op::SQ_BI_FILL_FORWARD,
            );
            for step in 0..items.len() {
                let i = if fwd { step } else { items.len() - 1 - step };
                if unwrap_val(items[i], c.st).tag() != VT::Null {
                    last = items[i];
                }
                out[i] = last;
            }
            c.ao(out)
        }
        Op::SQ_BI_UNSPARSIFY..=Op::SQ_BI_MELT => {
            eval_wrangle(id, c.args, c.st).map(SqBuiltinOut::One)
        }
        _ => eval_stats_builtin(id, c, hooks, limits),
    }
}

fn eval_stats_builtin(
    id: u16,
    c: &mut Cx<'_, '_>,
    hooks: &JqRuntimeHooks<'_>,
    limits: EvalLimits<'_>,
) -> Result<SqBuiltinOut, String> {
    let opt = |o: Option<f64>| Ok(SqBuiltinOut::One(o.map_or(VH::NULL, VH::from_f64)));
    type StatScalar = fn(&[f64]) -> Option<f64>;
    type StatVec = fn(&[f64]) -> Vec<f64>;
    let f1: Option<StatScalar> = match id {
        Op::SQ_BI_AVG | Op::SQ_BI_MEAN => Some(stats::mean),
        Op::SQ_BI_MEDIAN => Some(stats::median),
        Op::SQ_BI_VARIANCE => Some(|x| stats::variance(x, false)),
        Op::SQ_BI_STDDEV => Some(|x| stats::stddev(x, false)),
        Op::SQ_BI_SAMPLE_VARIANCE => Some(|x| stats::variance(x, true)),
        Op::SQ_BI_SAMPLE_STDDEV => Some(|x| stats::stddev(x, true)),
        Op::SQ_BI_IQR => Some(stats::iqr),
        Op::SQ_BI_MAD => Some(stats::mad),
        _ => None,
    };
    if let Some(f) = f1 {
        return opt(f(&c.nums(0)?));
    }
    let fv: Option<StatVec> = match id {
        Op::SQ_BI_MINMAX_SCALE => Some(stats::minmax_scale),
        Op::SQ_BI_CUMSUM => Some(stats::cumsum),
        Op::SQ_BI_CUMMIN => Some(stats::cummin),
        Op::SQ_BI_CUMMAX => Some(stats::cummax),
        Op::SQ_BI_DELTAS => Some(stats::deltas),
        _ => None,
    };
    if let Some(f) = fv {
        let out = f(&c.nums(0)?).into_iter().map(VH::from_f64).collect();
        return c.ao(out);
    }
    match id {
        Op::SQ_BI_PERCENTILE | Op::SQ_BI_EWMA => {
            let (xs, p) = (c.nums(0)?, c.f(1)?);
            opt(if id == Op::SQ_BI_PERCENTILE {
                stats::percentile(&xs, p)
            } else {
                stats::ewma(&xs, p)
            })
        }
        Op::SQ_BI_COV | Op::SQ_BI_CORR => {
            let (a, b) = (c.nums(0)?, c.nums(1)?);
            opt(if id == Op::SQ_BI_COV {
                stats::covariance(&a, &b)
            } else {
                stats::correlation(&a, &b)
            })
        }
        Op::SQ_BI_LINREG => Ok(SqBuiltinOut::One(
            match stats::linreg(&c.nums(0)?, &c.nums(1)?) {
                Some(r) => {
                    obj!(c.st; "slope" => VH::from_f64(r.slope), "intercept" => VH::from_f64(r.intercept), "r2" => VH::from_f64(r.r2))
                }
                None => VH::NULL,
            },
        )),
        Op::SQ_BI_MOVING_AVG => {
            let (nums, w) = (c.nums(0)?, c.i(1).unwrap_or(0));
            if w <= 0 {
                return Err(String::from("moving_avg window must be > 0"));
            }
            c.ao(stats::moving_avg(&nums, w as usize)
                .into_iter()
                .map(VH::from_f64)
                .collect())
        }
        Op::SQ_BI_HISTOGRAM => {
            let bins = c
                .i(1)
                .unwrap_or(10)
                .clamp(1, stats::MAX_HISTOGRAM_BINS as i64) as usize;
            let cancel = limits.cancel.or(hooks.cancel);
            let raw = stats::histogram(&c.nums(0)?, bins);
            let mut hs = Vec::with_capacity(raw.len());
            for (i, b) in raw.into_iter().enumerate() {
                if (i & 255) == 0 {
                    if cancel.is_some_and(CancelToken::is_cancelled) {
                        return Err(String::from("cancelled"));
                    }
                    check_sq_mem(c.st, limits, "histogram() exceeds memory limit")?;
                }
                hs.push(obj!(c.st; "lo" => VH::from_f64(b.low), "hi" => VH::from_f64(b.high), "count" => VH::from_i64(b.count as i64)));
            }
            c.ao(hs)
        }
        Op::SQ_BI_SUMMARY => Ok(SqBuiltinOut::One(match stats::summary(&c.nums(0)?) {
            None => VH::NULL,
            Some(s) => obj!(c.st;
                "count" => VH::from_i64(s.count as i64), "min" => VH::from_f64(s.min),
                "p25" => VH::from_f64(s.q1), "median" => VH::from_f64(s.median),
                "mean" => VH::from_f64(s.mean), "p75" => VH::from_f64(s.q3),
                "max" => VH::from_f64(s.max), "stddev" => VH::from_f64(s.stddev),
            ),
        })),
        _ => {
            let f: fn(&[f64]) -> Vec<Option<f64>> = match id {
                Op::SQ_BI_ZSCORE => stats::zscore,
                Op::SQ_BI_FRACTIONS => stats::fractions,
                _ => stats::pct_change,
            };
            let out = f(&c.nums(0)?)
                .into_iter()
                .map(|o| o.map_or(VH::NULL, VH::from_f64))
                .collect();
            c.ao(out)
        }
    }
}

pub(super) fn eval_sort_by_keys(
    args: &[VH],
    sq_specs: Option<&SqSpecs>,
    st: &mut VmStore<'_>,
) -> Result<VH, String> {
    let (rows, keys_arr) = (vh_to_arr(args[0], st)?, vh_to_arr(args[1], st)?);
    let dirs = sq_specs
        .and_then(|s| s.sort_dirs.get(as_i64(args[2], st).unwrap_or(0) as usize))
        .map_or(&[][..], Vec::as_slice);
    let kts: Vec<Vec<VH>> = keys_arr
        .into_iter()
        .map(|k| vh_to_arr(k, st))
        .collect::<Result<_, _>>()?;
    let mut idxs: Vec<usize> = (0..rows.len()).collect();
    idxs.sort_by(|&a, &b| {
        dirs.iter()
            .enumerate()
            .find_map(|(ki, &(desc, nf))| {
                let get = |r: usize| {
                    kts.get(r)
                        .and_then(|t| t.get(ki))
                        .copied()
                        .unwrap_or(VH::NULL)
                };
                match sq_cmp_sort(get(a), get(b), desc, nf, st) {
                    Ordering::Equal => None,
                    ord => Some(ord),
                }
            })
            .unwrap_or_else(|| a.cmp(&b))
    });
    Ok(st.alloc_array(idxs.into_iter().map(|i| rows[i]).collect()))
}

fn sq_group_key_eq(
    a: VH,
    b: VH,
    st: &mut VmStore<'_>,
    cancel: Option<&dyn CancelToken>,
) -> Result<bool, String> {
    let (au, bu) = (unwrap_val(a, st), unwrap_val(b, st));
    match (au.tag() == VT::Absent, bu.tag() == VT::Absent) {
        (true, true) => Ok(true),
        (true, false) | (false, true) => Ok(false),
        (false, false) => Ok(cmp_jq_checked(au, bu, st, cancel)? == Ordering::Equal),
    }
}

fn mix_key_val(acc: &mut u64, seed: u64, k: VH, st: &mut VmStore<'_>) {
    let mut mix = |v: u64| *acc = (*acc ^ v).wrapping_mul(0x0000_0100_0000_01b3);
    let u = unwrap_val(k, st);
    match u.tag() {
        VT::Absent => mix(0),
        VT::Null => mix(1),
        VT::Bool => mix(2 + u64::from(u.as_bool().unwrap_or(false))),
        VT::Int | VT::UInt | VT::Float | VT::Decimal64 | VT::ArenaDecimal128 | VT::ArenaBigInt => {
            let f = as_f64(u, st).unwrap_or(0.0);
            mix(4);
            if f.is_nan() {
                mix(f64::NAN.to_bits());
            } else if f == 0.0 {
                mix(0);
            } else if u.tag() == VT::ArenaBigInt && !f.is_finite() {
                mix(0x5a5a_5a5a_5a5a_5a5a);
                if let Some(slot) = u.arena_slot()
                    && let Some(ASK::BigInt(bi)) = st.arena.slot(slot).map(|s| &s.kind)
                {
                    mix(u64::from(bi.neg));
                    for &limb in &bi.limbs {
                        mix(limb);
                    }
                }
            } else {
                mix(f.to_bits());
            }
        }
        VT::StrInline | VT::StrSpan => {
            mix(5);
            mix(hash_bytes(st.str_bytes(&u), seed));
        }
        VT::BytesInline | VT::BytesSpan => {
            mix(6);
            mix(hash_bytes(st.str_bytes(&u), seed));
        }
        VT::Date32 => {
            mix(7);
            mix(u.as_date32().unwrap_or(0) as u64);
        }
        VT::Timestamp64 => {
            let (t, _, unit) = u.as_timestamp64().unwrap_or((0, 0, TimeUnit::Microsecond));
            let ns = timestamp_to_nanos(t, unit);
            mix(8);
            mix(ns as u64);
            mix((ns >> 64) as u64);
        }
        VT::ArenaArr => {
            let len = u
                .arena_slot()
                .and_then(|s| st.arena.slot(s))
                .map_or(0, |s| match &s.kind {
                    ASK::Array(v) => v.len(),
                    _ => 0,
                });
            mix(9);
            mix(len as u64);
        }
        VT::ArenaObj => {
            let len = u
                .arena_slot()
                .and_then(|s| st.arena.slot(s))
                .map_or(0, |s| match &s.kind {
                    ASK::Object(o) => o.entries.len(),
                    _ => 0,
                });
            mix(10);
            mix(len as u64);
        }
        VT::TreeNode => {
            if let Some((tid, nidx)) = u.as_tree_node()
                && let Some(tv) = st.tape_view(tid)
                && let Some(&node) = tv.nodes.get(nidx as usize)
            {
                match node.kind() {
                    Some(crate::model::NodeKind::Array) => {
                        mix(9);
                        mix(u64::from(tv.container_len(nidx).unwrap_or(0)));
                        return;
                    }
                    Some(crate::model::NodeKind::Object) => {
                        mix(10);
                        mix(tv.container_len_jq(nidx as usize).unwrap_or(0) as u64);
                        return;
                    }
                    _ => {}
                }
            }
            mix(11);
        }
        VT::VariantRef => {
            if let Some(vr) =
                decode_variant_framed(st.str_bytes(&u)).and_then(|(m, v)| VariantRef::decode(m, v))
            {
                match vr {
                    VariantRef::Array(a) => {
                        mix(9);
                        mix(a.len() as u64);
                        return;
                    }
                    VariantRef::Object(o) => {
                        mix(10);
                        mix(o.len() as u64);
                        return;
                    }
                    _ => {}
                }
            }
            mix(11);
        }
        _ => mix(11),
    }
}

#[inline]
fn hash_single_key(k: VH, st: &mut VmStore<'_>) -> u64 {
    let seed = st.arena.hash_seed();
    let mut acc = mix64(seed ^ 0xcbf2_9ce4_8422_2325u64);
    mix_key_val(&mut acc, seed, k, st);
    mix64(acc)
}

fn hash_group_key(kv: &[VH], st: &mut VmStore<'_>) -> u64 {
    let seed = st.arena.hash_seed();
    let mut acc = mix64(seed ^ 0xcbf2_9ce4_8422_2325u64);
    for &k in kv {
        mix_key_val(&mut acc, seed, k, st);
    }
    mix64(acc)
}

type GroupBucket = (Vec<VH>, Vec<VH>);

pub(super) fn eval_group_by_keys(
    args: &[VH],
    sq_specs: Option<&SqSpecs>,
    st: &mut VmStore<'_>,
    hooks: &JqRuntimeHooks<'_>,
) -> Result<VH, String> {
    let (rows, keys_arr) = (vh_to_arr(args[0], st)?, vh_to_arr(args[1], st)?);
    let (knames, sets) = sq_specs
        .and_then(|s| s.groups.get(as_i64(args[2], st).unwrap_or(0) as usize))
        .ok_or_else(|| String::from("invalid group spec slot"))?;
    let max_steps = eval_host(hooks).map_or(super::super::DEFAULT_MAX_STEPS, SqEvalHost::max_steps);
    let mut work = 0u64;
    let mut tick = |n: u64| -> Result<(), String> {
        work = work.saturating_add(n);
        if work > max_steps {
            return Err(String::from("step budget exceeded"));
        }
        if (work & 63) == 0 && hooks.cancel.is_some_and(CancelToken::is_cancelled) {
            return Err(String::from("cancelled"));
        }
        Ok(())
    };
    let mut row_keys = Vec::with_capacity(keys_arr.len());
    for kh in keys_arr {
        tick(1)?;
        let tup = vh_to_arr(kh, st)?;
        if tup
            .iter()
            .any(|&k| matches!(type_name_of(unwrap_val(k, st), st), "array" | "object"))
        {
            return Err(String::from("group by key must be a scalar value"));
        }
        row_keys.push(tup);
    }
    let (mut out, nbuckets) = (Vec::new(), rows.len().next_power_of_two().max(16));
    let mask = nbuckets - 1;
    for active in sets {
        let mut buckets: Vec<GroupBucket> = Vec::new();
        let mut index: Vec<Vec<usize>> = vec![Vec::new(); nbuckets];
        for (ri, &row) in rows.iter().enumerate() {
            tick(1)?;
            let kv: Vec<VH> = (0..knames.len())
                .map(|ki| {
                    if active.contains(&ki) {
                        row_keys
                            .get(ri)
                            .and_then(|t| t.get(ki))
                            .copied()
                            .unwrap_or(VH::ABSENT)
                    } else {
                        VH::NULL
                    }
                })
                .collect();
            let slot = (hash_group_key(&kv, st) as usize) & mask;
            let mut found = None;
            for &bi in &index[slot] {
                tick(1)?;
                let mut eq = true;
                for (&a, &b) in buckets[bi].0.iter().zip(&kv) {
                    if !sq_group_key_eq(a, b, st, hooks.cancel)? {
                        eq = false;
                        break;
                    }
                }
                if eq {
                    found = Some(bi);
                    break;
                }
            }
            if let Some(p) = found {
                buckets[p].1.push(row);
            } else {
                index[slot].push(buckets.len());
                buckets.push((kv, vec![row]));
            }
        }
        if buckets.is_empty() && knames.is_empty() {
            buckets.push((Vec::new(), Vec::new()));
        }
        for (kv, brows) in buckets {
            let g_obj = make_obj(
                knames
                    .iter()
                    .enumerate()
                    .map(|(ki, kn)| (kn.clone(), VH::from_bool(!active.contains(&ki))))
                    .collect(),
                st,
            );
            let (ka, ra) = (st.alloc_array(kv), st.alloc_array(brows));
            out.push(obj!(st; "keys" => ka, "grouping" => g_obj, "rows" => ra));
        }
    }
    Ok(st.alloc_array(out))
}

fn extract_str_list(h: VH, st: &mut VmStore<'_>) -> Result<Vec<String>, String> {
    if let Some(s) = vh_str(h, st) {
        return Ok(vec![s]);
    }
    vh_to_arr(h, st)?
        .into_iter()
        .map(|v| vh_str(v, st).ok_or_else(|| String::from("expected string element")))
        .collect()
}

fn flatten_vh(
    items: Vec<VH>,
    depth: usize,
    st: &mut VmStore<'_>,
    limits: EvalLimits<'_>,
    out: &mut Vec<VH>,
) -> Result<(), String> {
    let max_elems = limits
        .avail_elems(st.estimated_owned_bytes(), core::mem::size_of::<VH>())
        .min(MAX_FLATTEN_ELEMS);
    let mut stack: Vec<(Vec<VH>, usize, usize)> = vec![(items, 0, depth)];
    let mut ticks = 0u64;
    while let Some((cur, idx, rem)) = stack.last_mut() {
        if *idx >= cur.len() {
            stack.pop();
            continue;
        }
        ticks = ticks.wrapping_add(1);
        if (ticks & 63) == 0 && limits.cancel.is_some_and(CancelToken::is_cancelled) {
            return Err(String::from("cancelled"));
        }
        let it = cur[*idx];
        let rem_val = *rem;
        *idx += 1;
        if rem_val > 0
            && !matches!(unwrap_val(it, st).tag(), VT::Null | VT::Absent)
            && let Ok(sub) = vh_to_arr(it, st)
        {
            if stack.len() >= MAX_JSON_DEPTH {
                return Err(String::from("flatten: maximum nesting depth exceeded"));
            }
            stack.push((sub, 0, rem_val - 1));
        } else {
            if out.len() >= max_elems {
                return Err(String::from("flatten: output size limit exceeded"));
            }
            out.push(it);
        }
    }
    Ok(())
}

fn eval_wrangle(id: u16, args: &[VH], st: &mut VmStore<'_>) -> Result<VH, String> {
    let mut out = Vec::new();
    match id {
        Op::SQ_BI_UNSPARSIFY => {
            let (items, def_v) = (
                vh_to_arr(args[0], st)?,
                args.get(1).copied().unwrap_or(VH::NULL),
            );
            let (mut keys, mut parsed) = (Vec::new(), Vec::with_capacity(items.len()));
            for it in items {
                let es = vh_to_obj(it, st).ok();
                if let Some(ref e) = es {
                    for (k, _) in e {
                        if !keys.contains(k) {
                            keys.push(k.clone());
                        }
                    }
                }
                parsed.push((it, es));
            }
            for (orig, es) in parsed {
                out.push(match es {
                    Some(e) => make_obj(
                        keys.iter()
                            .map(|k| (k.clone(), find_entry(&e, k).unwrap_or(def_v)))
                            .collect(),
                        st,
                    ),
                    None => orig,
                });
            }
        }
        Op::SQ_BI_UNNEST => {
            let items = vh_to_arr(args[0], st).unwrap_or_else(|_| vec![args[0]]);
            let field =
                vh_str(args[1], st).ok_or_else(|| String::from("unnest field must be string"))?;
            for row in items {
                let Ok(es) = vh_to_obj(row, st) else { continue };
                let Some(fv) = find_entry(&es, &field).map(|v| unwrap_val(v, st)) else {
                    continue;
                };
                if matches!(fv.tag(), VT::Null | VT::Absent) {
                    continue;
                }
                if let Ok(elems) = vh_to_arr(fv, st) {
                    for el in elems {
                        let mut ne = es.clone();
                        upsert_entry(&mut ne, field.clone(), el);
                        out.push(make_obj(ne, st));
                    }
                } else {
                    out.push(row);
                }
            }
        }
        Op::SQ_BI_PIVOT => {
            let (items, id_keys) = (vh_to_arr(args[0], st)?, extract_str_list(args[1], st)?);
            let col_key =
                vh_str(args[2], st).ok_or_else(|| String::from("pivot col must be string"))?;
            let val_key =
                vh_str(args[3], st).ok_or_else(|| String::from("pivot val must be string"))?;
            type PivotGroups = Vec<(Vec<VH>, Vec<(String, VH)>)>;
            let (mut groups, mut cnames): (PivotGroups, Vec<String>) = (Vec::new(), Vec::new());
            for row in items {
                let ivals: Vec<VH> = id_keys
                    .iter()
                    .map(|k| vh_obj_get(row, k, st).unwrap_or(VH::NULL))
                    .collect();
                let cname = vh_obj_get(row, &col_key, st)
                    .and_then(|v| vh_display(v, st).ok())
                    .unwrap_or_default();
                if !cnames.contains(&cname) {
                    cnames.push(cname.clone());
                }
                let vval = vh_obj_get(row, &val_key, st).unwrap_or(VH::NULL);
                if let Some(p) = groups
                    .iter()
                    .position(|(g, _)| g.iter().zip(&ivals).all(|(&a, &b)| jq_equal(a, b, st)))
                {
                    upsert_entry(&mut groups[p].1, cname, vval);
                } else {
                    groups.push((ivals, vec![(cname, vval)]));
                }
            }
            for (ivals, es) in groups {
                out.push(make_obj(
                    id_keys
                        .iter()
                        .cloned()
                        .zip(ivals)
                        .chain(
                            cnames
                                .iter()
                                .map(|cn| (cn.clone(), find_entry(&es, cn).unwrap_or(VH::NULL))),
                        )
                        .collect(),
                    st,
                ));
            }
        }
        _ => {
            let (items, id_keys) = (vh_to_arr(args[0], st)?, extract_str_list(args[1], st)?);
            let var_n = args
                .get(2)
                .and_then(|&v| vh_str(v, st))
                .unwrap_or_else(|| String::from("variable"));
            let val_n = args
                .get(3)
                .and_then(|&v| vh_str(v, st))
                .unwrap_or_else(|| String::from("value"));
            for row in items {
                let Ok(es) = vh_to_obj(row, st) else { continue };
                for (k, v) in &es {
                    if id_keys.contains(k) {
                        continue;
                    }
                    let mut r: Vec<_> = id_keys
                        .iter()
                        .filter_map(|ik| find_entry(&es, ik).map(|iv| (ik.clone(), iv)))
                        .collect();
                    r.push((var_n.clone(), st.alloc_owned_str(k.as_bytes())));
                    r.push((val_n.clone(), *v));
                    out.push(make_obj(r, st));
                }
            }
        }
    }
    Ok(st.alloc_array(out))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::vm::value::BigIntVal;

    #[test]
    fn sq_agg_nan_bigint_approx_disc_histogram_cap_windows_oom_and_flatten_depth() {
        let mut st = VmStore::new(&[]);
        let hooks = JqRuntimeHooks::default();
        let lim = EvalLimits {
            max_mem_bytes: 0,
            max_work: usize::MAX,
            cancel: None,
            work_used: None,
        };

        // 1. `distinct` / `count_distinct` / `intersect` / `union` / `except` unify `NaN`s and
        //    match `ArenaBigInt` with equal `Float`.
        let nan1 = VH::from_f64(f64::NAN);
        let nan2 = VH::from_f64(f64::from_bits(0x7ff8_0000_0000_0001));
        let bi = st.alloc_bigint(BigIntVal::from_i128(1i128 << 64));
        let fl = VH::from_f64((1i128 << 64) as f64);
        let arr = st.alloc_array(vec![nan1, nan2, bi, fl]);
        let args = [arr];
        let mut cx = Cx {
            name: "distinct",
            args: &args,
            st: &mut st,
        };
        let SqBuiltinOut::One(dist) =
            eval_agg_builtin(Op::SQ_BI_DISTINCT, &mut cx, &hooks, lim).unwrap()
        else {
            panic!("expected single array");
        };
        assert_eq!(vh_to_arr(dist, &mut st).unwrap().len(), 2);

        // 2. `approx_count_distinct` distinguishes `1` vs `"1"` via type discriminant.
        let one_int = VH::from_i64(1);
        let one_str = st.alloc_owned_str(b"1");
        let mixed = st.alloc_array(vec![one_int, one_str]);
        let margs = [mixed];
        let mut cx = Cx {
            name: "approx_count_distinct",
            args: &margs,
            st: &mut st,
        };
        let SqBuiltinOut::One(est) =
            eval_agg_builtin(Op::SQ_BI_APPROX_COUNT_DISTINCT, &mut cx, &hooks, lim).unwrap()
        else {
            panic!("expected estimate");
        };
        assert_eq!(est.as_i64(), Some(2));

        // 3. `stats::histogram` caps bins at `MAX_HISTOGRAM_BINS` (65_536).
        let bins = stats::histogram(&[1.0, 2.0, 3.0], usize::MAX);
        assert_eq!(bins.len(), stats::MAX_HISTOGRAM_BINS);

        // 4. `SQ_BI_WINDOWS` enforces `max_mem_bytes`.
        let big_arr = st.alloc_array((0..500).map(VH::from_i64).collect());
        let wargs = [big_arr, VH::from_i64(250)];
        let tight = EvalLimits {
            max_mem_bytes: 16 * 1024,
            max_work: usize::MAX,
            cancel: None,
            work_used: None,
        };
        let mut cx = Cx {
            name: "windows",
            args: &wargs,
            st: &mut st,
        };
        let Err(err) = eval_agg_builtin(Op::SQ_BI_WINDOWS, &mut cx, &hooks, tight) else {
            panic!("expected memory limit error");
        };
        assert!(err.contains("memory limit"), "unexpected err: {err}");

        // 5. `flatten_vh` is iterative and rejects nesting past `MAX_JSON_DEPTH`.
        let mut nested = st.alloc_array(vec![VH::from_i64(1)]);
        for _ in 0..=MAX_JSON_DEPTH {
            nested = st.alloc_array(vec![nested]);
        }
        let mut out = Vec::new();
        let ferr = flatten_vh(vec![nested], usize::MAX, &mut st, lim, &mut out).unwrap_err();
        assert!(ferr.contains("depth"), "unexpected flatten err: {ferr}");
    }
}
