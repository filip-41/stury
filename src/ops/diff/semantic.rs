//! Sub-quadratic semantic & cross-format diff engine with Myers / Patience-Histogram LCS,
//! primary-key matching, move detection, and RFC 6902 JSON Patch (`no_std`, `#![forbid(unsafe_code)]`).

#![forbid(unsafe_code)]

use alloc::{
    collections::{BTreeMap, BTreeSet},
    format,
    string::String,
    vec,
    vec::Vec,
};

use super::{
    DiffError, DiffOp, DiffOptions, DiffValue, GOLDEN_SEED, IndexTable, KeyedIndex, PatchError,
    decode_pointer, encode_pointer, from_tape_depth, parse_json_value, parse_rfc6901_index,
    write_diff_value_fmt, write_json_str,
};
use crate::model::TreeTape;

const MAX_MYERS_WORK: usize = 1 << 22;
const SMALL_ARRAY_CUTOFF: usize = 64;
const MAX_FORWARD_MYERS_D: usize = 256;
const MAX_PATIENCE_SPLITS: usize = 32;
const MAX_HIST_SPLITS: usize = 16;
const HIST_BUCKET_CAP: usize = 64;

#[inline]
pub(crate) fn diff_seed(opts: &DiffOptions<'_>) -> u64 {
    if opts.seed != 0 {
        opts.seed
    } else {
        GOLDEN_SEED
    }
}

fn parse_ignore_path(raw: &str) -> Vec<String> {
    if raw.is_empty() {
        return Vec::new();
    }
    if raw.starts_with('/') {
        return decode_pointer(raw)
            .unwrap_or_else(|_| raw[1..].split('/').map(String::from).collect());
    }
    if !raw.starts_with('.') && raw.contains('/') {
        return raw
            .split('/')
            .filter(|s| !s.is_empty())
            .map(String::from)
            .collect();
    }
    let mut out = Vec::new();
    for part in raw.strip_prefix('.').unwrap_or(raw).split('.') {
        if let Some((head, mut rest)) = part.split_once('[') {
            if !head.is_empty() {
                out.push(String::from(head));
            }
            while let Some((idx, tail)) = rest.split_once(']') {
                out.push(String::from(if idx.is_empty() { "*" } else { idx }));
                let Some(next) = tail.strip_prefix('[') else {
                    break;
                };
                rest = next;
            }
        } else if !part.is_empty() {
            out.push(String::from(part));
        }
    }
    out
}

#[inline]
fn pattern_matches(pat: &[String], path: &[String], extra: Option<&str>) -> bool {
    crate::model::glob::match_segment_slice(pat, path, extra, true)
}

/// Computes a sequential structural diff transforming `a` into `b` across any two [`TreeTape`]s.
pub fn diff_tapes(
    a: &TreeTape<'_>,
    b: &TreeTape<'_>,
    opts: &DiffOptions<'_>,
) -> Result<Vec<DiffOp>, DiffError> {
    let rd = |t: &TreeTape<'_>| {
        from_tape_depth(t, 0, 0, opts.max_depth).map_err(|()| DiffError::DepthExceeded)
    };
    match (a.nodes().is_empty(), b.nodes().is_empty()) {
        (true, true) => Ok(Vec::new()),
        (true, false) | (false, true)
            if opts.max_ops == Some(0)
                || opts
                    .ignore_paths
                    .iter()
                    .any(|s| pattern_matches(&parse_ignore_path(s), &[], None)) =>
        {
            Ok(Vec::new())
        }
        (true, false) => Ok(vec![DiffOp::Add {
            path: String::new(),
            value: rd(b)?,
        }]),
        (false, true) => diff_values(&rd(a)?, &DiffValue::Null, opts),
        (false, false) => match super::tape::diff_tapes_fast(a, b, opts)? {
            Some(ops) => Ok(ops),
            None => diff_values(&rd(a)?, &rd(b)?, opts),
        },
    }
}

/// Computes a sequential structural diff transforming [`DiffValue`] `a` into `b`.
pub fn diff_values(
    a: &DiffValue,
    b: &DiffValue,
    opts: &DiffOptions<'_>,
) -> Result<Vec<DiffOp>, DiffError> {
    DiffCtx::run(
        ValueBackend(diff_seed(opts), core::marker::PhantomData),
        a,
        b,
        opts,
    )
}

/// Computes a sequential structural diff transforming [`ScalarValue`](crate::model::columnar::ScalarValue) `a` into `b`.
#[cfg(feature = "__columnar")]
pub fn diff_scalars(
    a: &crate::model::columnar::ScalarValue,
    b: &crate::model::columnar::ScalarValue,
    opts: &DiffOptions<'_>,
) -> Result<Vec<DiffOp>, DiffError> {
    let lhs = super::from_scalar_depth_checked(a, 0, opts.max_depth)
        .map_err(|()| DiffError::DepthExceeded)?;
    let rhs = super::from_scalar_depth_checked(b, 0, opts.max_depth)
        .map_err(|()| DiffError::DepthExceeded)?;
    diff_values(&lhs, &rhs, opts)
}

/// Serializes a slice of [`DiffOp`]s into an RFC 6902 JSON Patch document string.
pub fn diff_to_json_patch(ops: &[DiffOp]) -> Result<String, DiffError> {
    let mut out = Vec::with_capacity(ops.len().saturating_mul(48) + 2);
    out.push(b'[');
    for (i, op) in ops.iter().enumerate() {
        if i > 0 {
            out.push(b',');
        }
        let (name, from, value): (&[u8], Option<&str>, Option<&DiffValue>) = match op {
            DiffOp::Add { value, .. } => (b"add", None, Some(value)),
            DiffOp::Remove { .. } => (b"remove", None, None),
            DiffOp::Replace { value, .. } => (b"replace", None, Some(value)),
            DiffOp::Move { from, .. } => (b"move", Some(from), None),
            DiffOp::Copy { from, .. } => (b"copy", Some(from), None),
            DiffOp::Test { value, .. } => (b"test", None, Some(value)),
        };
        out.extend_from_slice(b"{\"op\":\"");
        out.extend_from_slice(name);
        out.push(b'"');
        if let Some(f) = from {
            out.extend_from_slice(b",\"from\":");
            write_json_str(f, &mut out);
        }
        out.extend_from_slice(b",\"path\":");
        write_json_str(op.path(), &mut out);
        if let Some(v) = value {
            out.extend_from_slice(b",\"value\":");
            write_diff_value_fmt(v, &mut out, 0, true)?;
        }
        out.push(b'}');
    }
    out.push(b']');
    Ok(String::from_utf8(out).unwrap_or_default())
}

/// Parses an RFC 6902 JSON Patch byte slice into a sequence of [`DiffOp`]s.
pub fn parse_json_patch(json: &[u8]) -> Result<Vec<DiffOp>, PatchError> {
    let bad = |message: String| PatchError::InvalidPatchJson { message };
    let DiffValue::Array(ref mut items) = parse_json_value(json)? else {
        return Err(bad("RFC 6902 patch root must be a JSON array".into()));
    };
    items
        .drain(..)
        .enumerate()
        .map(|(idx, mut item)| {
            let DiffValue::Object(ref mut fields) = item else {
                return Err(bad(format!("patch entry {idx} must be a JSON object")));
            };
            let (mut op_name, mut path, mut from, mut value) = (None, None, None, None);
            for (k, mut v) in fields.drain(..) {
                match (k.as_str(), &mut v) {
                    ("op", DiffValue::String(s)) => op_name = Some(core::mem::take(s)),
                    ("path", DiffValue::String(s)) => path = Some(core::mem::take(s)),
                    ("from", DiffValue::String(s)) => from = Some(core::mem::take(s)),
                    ("op" | "path" | "from", _) => {
                        return Err(bad(format!("patch entry {idx}: {k:?} must be a string")));
                    }
                    ("value", _) => value = Some(v),
                    _ => {}
                }
            }
            let need = |opt: Option<String>, f: &str| {
                opt.ok_or_else(|| bad(format!("patch entry {idx} missing {f:?}")))
            };
            let (op, path) = (need(op_name, "op")?, need(path, "path")?);
            decode_pointer(&path)?;
            let req_v = || value.ok_or_else(|| bad(format!("patch entry {idx} missing \"value\"")));
            match op.as_str() {
                "add" => Ok(DiffOp::Add {
                    path,
                    value: req_v()?,
                }),
                "remove" => Ok(DiffOp::Remove { path }),
                "replace" => Ok(DiffOp::Replace {
                    path,
                    old_value: None,
                    value: req_v()?,
                }),
                "test" => Ok(DiffOp::Test {
                    path,
                    value: req_v()?,
                }),
                "move" | "copy" => {
                    let from = need(from, "from")?;
                    decode_pointer(&from)?;
                    Ok(if op == "move" {
                        DiffOp::Move { from, path }
                    } else {
                        DiffOp::Copy { from, path }
                    })
                }
                other => Err(bad(format!("patch entry {idx}: unknown op {other:?}"))),
            }
        })
        .collect()
}

// Core generic differ with raw-op staging for cross-container move detection

type Span = (usize, usize, usize, usize);
pub(crate) type ArrPair<T> = Option<(Vec<T>, Vec<T>)>;

pub(crate) trait DiffBackend: Sized {
    type Node: Copy;
    fn eq(&self, a: (bool, Self::Node), b: (bool, Self::Node)) -> bool;
    fn hash(&self, right: bool, n: Self::Node) -> u64;
    fn diff_container(
        ctx: &mut DiffCtx<'_, Self>,
        a: Self::Node,
        b: Self::Node,
        depth: usize,
    ) -> Result<ArrPair<Self::Node>, DiffError>;
    fn key_field(&self, right: bool, n: Self::Node, key: &str) -> Option<Self::Node>;
    fn materialize(&self, right: bool, n: Self::Node) -> Result<DiffValue, DiffError>;
}

enum RawData<V> {
    Add(V),
    Remove(V),
    Replace(Option<V>, V),
    Move(Vec<String>),
}

struct RawOp<V> {
    path: Vec<String>,
    data: RawData<V>,
    hash: u64,
    dead: bool,
}

enum DiffTask<N> {
    PopPath,
    Child(String, N, N, usize),
    Leaf(String, bool, N),
    Move(String, String),
}

pub(crate) struct DiffCtx<'a, B: DiffBackend> {
    pub(crate) b: B,
    pub(crate) opts: &'a DiffOptions<'a>,
    ignore: Vec<Vec<String>>,
    path: Vec<String>,
    raw_ops: Vec<RawOp<B::Node>>,
    tasks: Vec<DiffTask<B::Node>>,
    work: usize,
}

impl<'a, B: DiffBackend> DiffCtx<'a, B> {
    pub(crate) fn run(
        b: B,
        ra: B::Node,
        rb: B::Node,
        opts: &'a DiffOptions<'a>,
    ) -> Result<Vec<DiffOp>, DiffError> {
        let mut c = Self {
            b,
            opts,
            ignore: opts
                .ignore_paths
                .iter()
                .map(|s| parse_ignore_path(s))
                .collect(),
            path: vec![],
            raw_ops: vec![],
            tasks: vec![],
            work: MAX_MYERS_WORK,
        };
        c.diff_root(ra, rb)?;
        if opts.detect_moves && c.raw_ops.len() >= 2 {
            collapse_cross_moves(&mut c.raw_ops, |&o, &n| c.b.eq((false, o), (true, n)));
        }
        let b = &c.b;
        c.raw_ops
            .into_iter()
            .filter(|ro| !ro.dead)
            .take(opts.max_ops.unwrap_or(usize::MAX))
            .map(|ro| {
                let path = encode_pointer(&ro.path);
                Ok(match ro.data {
                    RawData::Add(v) => DiffOp::Add {
                        path,
                        value: b.materialize(true, v)?,
                    },
                    RawData::Remove(_) => DiffOp::Remove { path },
                    RawData::Replace(ov, v) => DiffOp::Replace {
                        path,
                        old_value: ov.map(|o| b.materialize(false, o)).transpose()?,
                        value: b.materialize(true, v)?,
                    },
                    RawData::Move(f) => DiffOp::Move {
                        from: encode_pointer(&f),
                        path,
                    },
                })
            })
            .collect()
    }
    #[inline(always)]
    fn is_ignored(&self, extra: Option<&str>) -> bool {
        !self.ignore.is_empty() && self.is_ignored_cold(extra)
    }
    #[cold]
    fn is_ignored_cold(&self, extra: Option<&str>) -> bool {
        self.ignore
            .iter()
            .any(|pat| pattern_matches(pat, &self.path, extra))
    }
    #[inline]
    fn at_op_limit(&self) -> bool {
        let mul = 1 + usize::from(self.opts.detect_moves);
        self.opts
            .max_ops
            .is_some_and(|c| self.raw_ops.len() >= c.saturating_mul(mul))
    }
    fn push_raw(&mut self, extra: Option<String>, data: RawData<B::Node>, hash: u64) {
        if !self.at_op_limit() {
            let mut path = self.path.clone();
            path.extend(extra);
            self.raw_ops.push(RawOp {
                path,
                data,
                hash,
                dead: false,
            });
        }
    }
    pub(crate) fn push_replace(&mut self, a: B::Node, b: B::Node) {
        let ov = self.opts.include_old_values.then_some(a);
        self.push_raw(None, RawData::Replace(ov, b), 0);
    }
    pub(crate) fn queue_child(&mut self, seg: String, a: B::Node, b: B::Node, d: usize) {
        if !self.is_ignored(Some(&seg)) {
            self.tasks.push(DiffTask::Child(seg, a, b, d + 1));
        }
    }
    pub(crate) fn queue_leaf(&mut self, seg: String, right: bool, node: B::Node) {
        if !self.is_ignored(Some(&seg)) {
            self.tasks.push(DiffTask::Leaf(seg, right, node));
        }
    }
    fn queue_move(&mut self, from_seg: String, to_seg: String) {
        if !self.is_ignored(Some(&from_seg)) && !self.is_ignored(Some(&to_seg)) {
            self.tasks.push(DiffTask::Move(from_seg, to_seg));
        }
    }
    fn expand_node(&mut self, a: B::Node, nb: B::Node, depth: usize) -> Result<(), DiffError> {
        let mark = self.tasks.len();
        if let Some((xs, ys)) = B::diff_container(self, a, nb, depth)? {
            self.diff_arrays(&xs, &ys, depth);
        }
        self.tasks[mark..].reverse();
        Ok(())
    }
    fn diff_root(&mut self, ra: B::Node, rb: B::Node) -> Result<(), DiffError> {
        if !self.at_op_limit() && !self.is_ignored(None) && !self.b.eq((false, ra), (true, rb)) {
            self.expand_node(ra, rb, 0)?;
        }
        while let Some(task) = self.tasks.pop() {
            match task {
                DiffTask::PopPath => {
                    self.path.pop();
                }
                DiffTask::Leaf(seg, right, node) => {
                    let h = if self.opts.detect_moves {
                        self.b.hash(right, node)
                    } else {
                        0
                    };
                    let d = if right {
                        RawData::Add(node)
                    } else {
                        RawData::Remove(node)
                    };
                    self.push_raw(Some(seg), d, h);
                }
                DiffTask::Move(from_seg, to_seg) => {
                    let mut from = self.path.clone();
                    from.push(from_seg);
                    self.push_raw(Some(to_seg), RawData::Move(from), 0);
                }
                DiffTask::Child(seg, a, b, depth) => {
                    if depth > self.opts.max_depth {
                        return Err(DiffError::DepthExceeded);
                    }
                    if !self.at_op_limit() && !self.b.eq((false, a), (true, b)) {
                        self.path.push(seg);
                        self.tasks.push(DiffTask::PopPath);
                        self.expand_node(a, b, depth)?;
                    }
                }
            }
        }
        Ok(())
    }
    fn diff_arrays(&mut self, xs: &[B::Node], ys: &[B::Node], depth: usize) {
        if xs.is_empty() || ys.is_empty() {
            for (j, &y) in ys.iter().enumerate() {
                self.queue_leaf(format!("{j}"), true, y);
            }
            for &x in xs {
                self.queue_leaf(String::from("0"), false, x);
            }
            return;
        }
        if let Some(k) = self.opts.array_key
            && let Some(align) = try_keyed_align(&self.b, xs, ys, k, self.opts.detect_moves)
        {
            self.emit_array_from_align(xs, ys, &align, depth, true);
            return;
        }
        let hx: Vec<u64> = xs.iter().map(|&n| self.b.hash(false, n)).collect();
        let hy: Vec<u64> = ys.iter().map(|&n| self.b.hash(true, n)).collect();
        let sv = Seq(&self.b, xs, ys, &hx, &hy);
        let mut align = SeqAlign::new(xs.len(), ys.len());
        let (x0, x1, y0, y1) = sv.trim((0, xs.len(), 0, ys.len()), &mut self.work, &mut align);
        if x0 < x1 && y0 < y1 {
            let (nx, ny, cap) = (x1 - x0, y1 - y0, self.opts.max_myers_edits.max(1));
            let small = nx <= SMALL_ARRAY_CUTOFF && ny <= SMALL_ARRAY_CUTOFF;
            let lim = if small { nx + ny } else { cap };
            if !((small || nx.abs_diff(ny) <= cap)
                && myers_align_span(&sv, (x0, x1, y0, y1), lim, &mut self.work, &mut align))
            {
                patience_histogram_align(&sv, (x0, x1, y0, y1), &mut self.work, &mut align);
            }
        }
        if self.opts.detect_moves {
            pair_intra_array_moves(&sv, &mut align);
        }
        self.emit_array_from_align(xs, ys, &align, depth, false);
    }

    fn emit_array_from_align(
        &mut self,
        xs: &[B::Node],
        ys: &[B::Node],
        align: &SeqAlign,
        depth: usize,
        is_keyed: bool,
    ) {
        if xs.len() == ys.len()
            && (0..ys.len()).all(|j| {
                (align.move_src[j], align.move_dst[j]) == (None, None)
                    && (align.pair_x[j] == Some(j)
                        || (!is_keyed && (align.pair_x[j], align.pair_y[j]) == (None, None)))
            })
        {
            for j in (0..ys.len()).filter(|&j| !align.exact[j]) {
                self.queue_child(format!("{j}"), xs[j], ys[j], depth);
            }
            return;
        }
        let mut live = LiveSeq::new(xs.len(), align.move_src.iter().any(Option::is_some));
        for (j, &y_val) in ys.iter().enumerate() {
            let matched = if let Some(ti) = align.pair_x[j] {
                loop {
                    let cur = live.head().unwrap();
                    if cur == ti {
                        break;
                    }
                    if align.move_src[cur].is_some() {
                        self.queue_move(format!("{}", live.pos_of(j, ti)), format!("{j}"));
                        break;
                    }
                    self.queue_leaf(format!("{j}"), false, xs[cur]);
                    live.kill(cur);
                }
                Some((ti, align.exact[j]))
            } else if let Some(si) = align.move_dst[j] {
                let pos = live.pos_of(j, si);
                if pos != j {
                    self.queue_move(format!("{pos}"), format!("{j}"));
                }
                Some((si, align.exact[j]))
            } else if !is_keyed
                && let Some(cur) = live.head()
                && (align.pair_y[cur], align.move_src[cur]) == (None, None)
            {
                Some((cur, false))
            } else {
                self.queue_leaf(format!("{j}"), true, y_val);
                None
            };
            if let Some((i, exact)) = matched {
                live.kill(i);
                if !exact {
                    self.queue_child(format!("{j}"), xs[i], y_val, depth);
                }
            }
        }
        while let Some(cur) = live.head() {
            self.queue_leaf(format!("{}", ys.len()), false, xs[cur]);
            live.kill(cur);
        }
    }
}

struct ValueBackend<'a>(u64, core::marker::PhantomData<&'a DiffValue>);

impl<'a> DiffBackend for ValueBackend<'a> {
    type Node = &'a DiffValue;

    #[inline]
    fn eq(&self, (_, a): (bool, &'a DiffValue), (_, b): (bool, &'a DiffValue)) -> bool {
        a.kind_tag() == b.kind_tag() && a.semantically_eq(b)
    }
    #[inline]
    fn hash(&self, _: bool, n: &'a DiffValue) -> u64 {
        n.content_hash(self.0)
    }
    fn diff_container(
        ctx: &mut DiffCtx<'_, Self>,
        a: &'a DiffValue,
        b: &'a DiffValue,
        depth: usize,
    ) -> Result<ArrPair<&'a DiffValue>, DiffError> {
        match (a, b) {
            (DiffValue::Object(oa), DiffValue::Object(ob)) => {
                let ma: BTreeMap<_, _> = oa.iter().map(|(k, v)| (k.as_str(), v)).collect();
                let mb: BTreeMap<_, _> = ob.iter().map(|(k, v)| (k.as_str(), v)).collect();
                let mut seen = BTreeSet::new();
                for (k, _) in oa.iter().filter(|(k, _)| seen.insert(k.as_str())) {
                    match mb.get(k.as_str()) {
                        Some(&vb) => ctx.queue_child(k.clone(), ma[k.as_str()], vb, depth),
                        None => ctx.queue_leaf(k.clone(), false, ma[k.as_str()]),
                    }
                }
                for (k, _) in ob.iter().filter(|(k, _)| seen.insert(k.as_str())) {
                    ctx.queue_leaf(k.clone(), true, mb[k.as_str()]);
                }
                Ok(None)
            }
            (DiffValue::Array(xs), DiffValue::Array(ys)) => {
                Ok(Some((xs.iter().collect(), ys.iter().collect())))
            }
            _ => {
                ctx.push_replace(a, b);
                Ok(None)
            }
        }
    }
    fn key_field(&self, _: bool, n: &'a DiffValue, key: &str) -> Option<&'a DiffValue> {
        n.get_field(key).filter(|v| v.is_scalar())
    }
    #[inline]
    fn materialize(&self, _: bool, n: &'a DiffValue) -> Result<DiffValue, DiffError> {
        Ok(n.clone())
    }
}

// Sequence Alignment: Primary-Key, Bounded Forward Myers, Patience/Histogram, LIS

struct SeqAlign {
    pair_y: Vec<Option<usize>>,
    pair_x: Vec<Option<usize>>,
    exact: Vec<bool>,
    move_src: Vec<Option<usize>>,
    move_dst: Vec<Option<usize>>,
}

impl SeqAlign {
    fn new(nx: usize, ny: usize) -> Self {
        Self {
            pair_y: vec![None; nx],
            pair_x: vec![None; ny],
            exact: vec![false; ny],
            move_src: vec![None; nx],
            move_dst: vec![None; ny],
        }
    }
    #[inline]
    fn anchor(&mut self, i: usize, j: usize, exact: bool) {
        (self.pair_y[i], self.pair_x[j], self.exact[j]) = (Some(j), Some(i), exact);
    }
}

struct Seq<'a, B: DiffBackend>(&'a B, &'a [B::Node], &'a [B::Node], &'a [u64], &'a [u64]);

impl<B: DiffBackend> Seq<'_, B> {
    #[inline]
    fn eq(&self, i: usize, j: usize, work: &mut usize, hash_only: bool) -> bool {
        if *work == 0 {
            return false;
        }
        *work -= 1;
        self.3[i] == self.4[j] && (hash_only || self.0.eq((false, self.1[i]), (true, self.2[j])))
    }
    fn trim(
        &self,
        (mut x0, mut x1, mut y0, mut y1): Span,
        work: &mut usize,
        align: &mut SeqAlign,
    ) -> Span {
        while x0 < x1 && y0 < y1 && self.eq(x0, y0, work, false) {
            align.anchor(x0, y0, true);
            (x0, y0) = (x0 + 1, y0 + 1);
        }
        while x0 < x1 && y0 < y1 && self.eq(x1 - 1, y1 - 1, work, false) {
            (x1, y1) = (x1 - 1, y1 - 1);
            align.anchor(x1, y1, true);
        }
        (x0, x1, y0, y1)
    }
}

fn try_keyed_align<B: DiffBackend>(
    b: &B,
    xs: &[B::Node],
    ys: &[B::Node],
    key: &str,
    detect_moves: bool,
) -> Option<SeqAlign> {
    let build = |right: bool, items: &[B::Node]| {
        KeyedIndex::build_with(
            items,
            |&it| {
                b.key_field(right, it, key)
                    .map(|kv| (kv, b.hash(right, kv)))
            },
            |l, r| b.eq((right, l), (right, r)),
        )
    };
    let (ix, iy) = (build(false, xs)?, build(true, ys)?);
    let matched: Vec<_> = iy
        .keys
        .iter()
        .enumerate()
        .filter_map(|(j, &(kv, h))| {
            ix.find_with(h, |k| b.eq((false, k), (true, kv)))
                .map(|i| (i, j))
        })
        .collect();
    let mut align = SeqAlign::new(xs.len(), ys.len());
    let x_seq: Vec<_> = matched.iter().map(|&(i, _)| i).collect();
    let mut in_lis = vec![false; matched.len()];
    for pos in lis_indices(&x_seq) {
        in_lis[pos] = true;
    }
    for (idx, &(i, j)) in matched.iter().enumerate() {
        let eq = b.eq((false, xs[i]), (true, ys[j]));
        if in_lis[idx] {
            align.anchor(i, j, eq);
        } else if detect_moves {
            (align.move_src[i], align.move_dst[j], align.exact[j]) = (Some(j), Some(i), eq);
        }
    }
    Some(align)
}

fn lis_indices(seq: &[usize]) -> Vec<usize> {
    let (mut tails, mut prev) = (Vec::new(), vec![usize::MAX; seq.len()]);
    for (k, &val) in seq.iter().enumerate() {
        let pos = tails.partition_point(|&ti| seq[ti] < val);
        if pos > 0 {
            prev[k] = tails[pos - 1];
        }
        if pos == tails.len() {
            tails.push(k);
        } else {
            tails[pos] = k;
        }
    }
    let mut out = Vec::with_capacity(tails.len());
    let mut cur = tails.last().copied().unwrap_or(usize::MAX);
    while cur != usize::MAX {
        out.push(cur);
        cur = prev[cur];
    }
    out.reverse();
    out
}

fn myers_align_span<B: DiffBackend>(
    sv: &Seq<'_, B>,
    (sx0, sx1, sy0, sy1): Span,
    edit_cap: usize,
    work: &mut usize,
    align: &mut SeqAlign,
) -> bool {
    let (nx, ny) = (sx1 - sx0, sy1 - sy0);
    let max_d = edit_cap.min(nx + ny).min(MAX_FORWARD_MYERS_D);
    if *work == 0 || nx.abs_diff(ny) > max_d {
        return false;
    }
    if nx == 0 || ny == 0 {
        return true;
    }
    let off = max_d + 1;
    let (mut v, mut trace, mut found) = (vec![0u32; 2 * max_d + 3], Vec::new(), None);
    'outer: for d in 0..=max_d {
        if d > 0 {
            trace.extend_from_slice(&v[off - (d - 1)..=off + (d - 1)]);
        }
        let d_i = d as isize;
        let mut k = -d_i;
        while k <= d_i {
            let idx = (off as isize + k) as usize;
            let mut x = if d == 0 {
                0
            } else if k == -d_i || (k != d_i && v[idx - 1] < v[idx + 1]) {
                v[idx + 1] as usize
            } else {
                v[idx - 1] as usize + 1
            };
            let mut y = (x as isize - k) as usize;
            while x < nx && y < ny && sv.eq(sx0 + x, sy0 + y, work, true) {
                (x, y) = (x + 1, y + 1);
            }
            if *work == 0 {
                return false;
            }
            v[idx] = x as u32;
            if x >= nx && y >= ny {
                found = Some(d);
                break 'outer;
            }
            k += 2;
        }
    }
    let Some(ed) = found else { return false };
    let (mut x, mut y) = (nx, ny);
    for step in (0..=ed).rev() {
        let (px, py) = if step == 0 {
            (0, 0)
        } else {
            let prev = &trace[(step - 1) * (step - 1)..step * step];
            let (mid, s_i, k) = ((step - 1) as isize, step as isize, x as isize - y as isize);
            let pk = if k == -s_i
                || (k != s_i && prev[(mid + k - 1) as usize] < prev[(mid + k + 1) as usize])
            {
                k + 1
            } else {
                k - 1
            };
            let px = prev[(mid + pk) as usize] as usize;
            (px, (px as isize - pk) as usize)
        };
        while x > px && y > py {
            (x, y) = (x - 1, y - 1);
            if sv.0.eq((false, sv.1[sx0 + x]), (true, sv.2[sy0 + y])) {
                align.anchor(sx0 + x, sy0 + y, true);
            }
        }
        (x, y) = (px, py);
    }
    true
}

fn patience_histogram_align<B: DiffBackend>(
    sv: &Seq<'_, B>,
    init: Span,
    work: &mut usize,
    align: &mut SeqAlign,
) {
    let mut spans = vec![(init.0, init.1, init.2, init.3, 0usize, 0usize)];
    let (mut next_x, mut next_y) = (vec![-1i32; sv.1.len()], vec![-1i32; sv.2.len()]);
    while let Some((sx0, sx1, sy0, sy1, pat_depth, hist_depth)) = spans.pop() {
        let (sx0, sx1, sy0, sy1) = sv.trim((sx0, sx1, sy0, sy1), work, align);
        let (nx, ny) = (sx1 - sx0, sy1 - sy0);
        if *work == 0 || nx == 0 || ny == 0 {
            continue;
        }
        if nx <= SMALL_ARRAY_CUTOFF && ny <= SMALL_ARRAY_CUTOFF {
            let _ = myers_align_span(sv, (sx0, sx1, sy0, sy1), nx + ny, work, align);
            continue;
        }
        *work = work.saturating_sub(nx + ny);
        if *work == 0 {
            return;
        }
        let (mut tbl, mut bkt) = (
            IndexTable::new(nx, 0),
            Vec::<(i32, i32, u32, u32)>::with_capacity(nx),
        );
        for p in (sx0..sx1).rev() {
            if let Some(bi) = tbl.get(sv.3[p], |bi| {
                sv.0.eq((false, sv.1[bkt[bi].0 as usize]), (false, sv.1[p]))
            }) {
                (next_x[p], bkt[bi].0, bkt[bi].2) = (bkt[bi].0, p as i32, bkt[bi].2 + 1);
            } else {
                tbl.insert_unique(bkt.len(), sv.3[p], |_| false);
                bkt.push((p as i32, -1, 1, 0));
                next_x[p] = -1;
            }
        }
        for q in (sy0..sy1).rev() {
            if let Some(bi) = tbl.get(sv.4[q], |bi| {
                sv.0.eq((false, sv.1[bkt[bi].0 as usize]), (true, sv.2[q]))
            }) {
                (next_y[q], bkt[bi].1, bkt[bi].3) = (bkt[bi].1, q as i32, bkt[bi].3 + 1);
            }
        }
        let mut uniq: Vec<(usize, usize)> = bkt
            .iter()
            .filter(|b| b.2 == 1 && b.3 == 1)
            .map(|b| (b.1 as usize, b.0 as usize))
            .collect();
        let is_pat = !uniq.is_empty();
        let anchors: Vec<(usize, usize)> = if is_pat {
            uniq.sort_unstable_by_key(|&(y, _)| y);
            let xs_u: Vec<usize> = uniq.iter().map(|&(_, x)| x).collect();
            lis_indices(&xs_u)
                .into_iter()
                .map(|k| (uniq[k].1, uniq[k].0))
                .collect()
        } else if hist_depth < MAX_HIST_SPLITS
            && let Some(&b) = bkt
                .iter()
                .filter(|b| b.3 > 0 && (b.2 as usize) <= HIST_BUCKET_CAP)
                .min_by_key(|b| b.2 + b.3)
        {
            let (mut px, mut py, mut pts) = (b.0, b.1, Vec::new());
            while px >= 0 && py >= 0 {
                pts.push((px as usize, py as usize));
                (px, py) = (next_x[px as usize], next_y[py as usize]);
            }
            pts
        } else {
            continue;
        };
        let (next_hist, push_ok) = (
            hist_depth + usize::from(!is_pat),
            !is_pat || pat_depth + 1 < MAX_PATIENCE_SPLITS,
        );
        let (mut px, mut py, base_len) = (sx0, sy0, spans.len());
        for (ax, ay) in anchors {
            align.anchor(ax, ay, true);
            if push_ok && px < ax && py < ay {
                spans.push((px, ax, py, ay, pat_depth + 1, next_hist));
            }
            (px, py) = (ax + 1, ay + 1);
        }
        if push_ok && px < sx1 && py < sy1 {
            spans.push((px, sx1, py, sy1, pat_depth + 1, next_hist));
        }
        spans[base_len..].reverse();
    }
}

fn pair_intra_array_moves<B: DiffBackend>(sv: &Seq<'_, B>, align: &mut SeqAlign) {
    let unmatched = align.pair_y.iter().filter(|p| p.is_none()).count();
    if unmatched == 0 {
        return;
    }
    let mut tbl = IndexTable::new(unmatched, sv.1.len());
    for i in (0..sv.1.len()).filter(|&i| align.pair_y[i].is_none()) {
        tbl.insert_fifo(i, sv.3[i], |r| sv.0.eq((false, sv.1[r]), (false, sv.1[i])));
    }
    for j in (0..sv.2.len()).filter(|&j| align.pair_x[j].is_none()) {
        if let Some(i) = tbl.pop_fifo(sv.4[j], |r| sv.0.eq((false, sv.1[r]), (true, sv.2[j]))) {
            (align.move_src[i], align.move_dst[j], align.exact[j]) = (Some(j), Some(i), true);
        }
    }
}

// Live array index tracker: O(1) amortized head + O(log N) Fenwick tree for moves

struct LiveSeq {
    alive: Vec<bool>,
    cursor: usize,
    bit: Vec<i32>,
}

impl LiveSeq {
    fn new(n: usize, has_moves: bool) -> Self {
        let bit = if has_moves {
            (0..=n).map(|k| (k & k.wrapping_neg()) as i32).collect()
        } else {
            Vec::new()
        };
        Self {
            alive: vec![true; n],
            cursor: 0,
            bit,
        }
    }
    #[inline]
    fn head(&mut self) -> Option<usize> {
        while self.cursor < self.alive.len() && !self.alive[self.cursor] {
            self.cursor += 1;
        }
        (self.cursor < self.alive.len()).then_some(self.cursor)
    }
    #[inline]
    fn kill(&mut self, i: usize) {
        self.alive[i] = false;
        let mut k = i + 1;
        while k < self.bit.len() {
            self.bit[k] -= 1;
            k += k & k.wrapping_neg();
        }
    }
    #[inline]
    fn pos_of(&self, prefix_len: usize, id: usize) -> usize {
        let (mut s, mut k) = (prefix_len, id);
        while k > 0 {
            s += self.bit[k] as usize;
            k &= k - 1;
        }
        s
    }
}

// Safe cross-container move collapsing

fn op_touches_or_shifts<V>(op: &RawOp<V>, target: &[String]) -> bool {
    let overlaps = |p: &[String]| target.starts_with(p) || p.starts_with(target);
    let from = match &op.data {
        RawData::Move(f) => Some(f.as_slice()),
        _ => None,
    };
    !op.dead
        && (overlaps(&op.path)
            || from.is_some_and(overlaps)
            || (!matches!(op.data, RawData::Replace(_, _))
                && (0..target.len()).any(|d| {
                    let hits = |p: &[String]| p.len() == d + 1 && p.starts_with(&target[..d]);
                    parse_rfc6901_index(&target[d]).is_some()
                        && (hits(&op.path) || from.is_some_and(hits))
                })))
}

const CROSS_MOVE_BUCKET_CAP: usize = 64;

fn collapse_cross_moves<V>(raw_ops: &mut [RawOp<V>], mut eq: impl FnMut(&V, &V) -> bool) {
    let mut rem_by_hash: BTreeMap<u64, Vec<usize>> = BTreeMap::new();
    for (idx, op) in raw_ops.iter().enumerate() {
        if !op.dead && matches!(op.data, RawData::Remove(_)) && !op.path.is_empty() {
            let bucket = rem_by_hash.entry(op.hash).or_default();
            if bucket.len() <= CROSS_MOVE_BUCKET_CAP {
                bucket.push(idx);
            }
        }
    }
    if rem_by_hash.is_empty() {
        return;
    }
    let mut scan_budget = raw_ops.len().saturating_mul(16);
    for a in 0..raw_ops.len() {
        if scan_budget == 0 {
            break;
        }
        if raw_ops[a].dead || raw_ops[a].path.is_empty() {
            continue;
        }
        let (RawData::Add(new_v), Some(cands)) =
            (&raw_ops[a].data, rem_by_hash.get_mut(&raw_ops[a].hash))
        else {
            continue;
        };
        if cands.is_empty() || cands.len() > CROSS_MOVE_BUCKET_CAP {
            continue;
        }
        let mut chosen = None;
        for (ci, &r) in cands.iter().enumerate() {
            if scan_budget == 0 {
                break;
            }
            scan_budget -= 1;
            let RawData::Remove(ref old_v) = raw_ops[r].data else {
                continue;
            };
            if raw_ops[r].dead || !eq(old_v, new_v) || raw_ops[a].path.starts_with(&raw_ops[r].path)
            {
                continue;
            }
            let range = if r < a { (r + 1)..a } else { a..r };
            let mut safe = true;
            for op in &raw_ops[range] {
                if scan_budget == 0 {
                    safe = false;
                    break;
                }
                scan_budget -= 1;
                if op_touches_or_shifts(op, &raw_ops[r].path)
                    || op_touches_or_shifts(&raw_ops[r], &op.path)
                    || matches!(&op.data, RawData::Move(f) if op_touches_or_shifts(&raw_ops[r], f))
                {
                    safe = false;
                    break;
                }
            }
            if safe {
                chosen = Some((ci, r));
                break;
            }
        }
        if let Some((ci, r)) = chosen {
            cands.remove(ci);
            (raw_ops[r].dead, raw_ops[a].data) = (true, RawData::Move(raw_ops[r].path.clone()));
        }
    }
}

#[cfg(all(test, feature = "fmt-json"))]
mod tests {
    use alloc::{string::String, vec};

    use super::{diff_tapes, diff_values};
    use crate::formats::json::build;
    use crate::ops::diff::{DiffOp, DiffOptions, DiffValue};

    #[test]
    fn diff_ignore_paths_exact_wildcard_and_normalized_on_tapes_and_values() {
        let a_raw = br#"{
            "meta": {"timestamp": 100, "ver": 1},
            "debug": {"trace": "old", "depth": 2},
            "a/b": {"c~d": "ignore-me", "keep": 1},
            "items": [
                {"id": 1, "name": "alpha", "updated_at": 10, "nonce": "x"},
                {"id": 2, "name": "beta", "updated_at": 20, "nonce": "y"}
            ],
            "deep": {"nested": {"etag": "e1", "ok": true}},
            "ignored_src": "SHARED_PAYLOAD"
        }"#;
        let b_raw = br#"{
            "meta": {"timestamp": 999, "ver": 2},
            "debug": {"trace": "new", "extra": 9},
            "a/b": {"c~d": "changed", "keep": 1},
            "items": [
                {"id": 1, "name": "alpha", "updated_at": 11, "nonce": "x2"},
                {"id": 2, "name": "BETA", "updated_at": 22, "nonce": "y2"}
            ],
            "deep": {"nested": {"etag": "e2", "ok": true}},
            "kept_dst": "SHARED_PAYLOAD"
        }"#;
        let ta = build(a_raw).unwrap();
        let tb = build(b_raw).unwrap();
        let va = DiffValue::from_tape(&ta, 0);
        let vb = DiffValue::from_tape(&tb, 0);

        let opts = DiffOptions {
            ignore_paths: vec![
                String::from("/meta/timestamp"),
                String::from("/debug"),
                String::from("/a~1b/c~0d"),
                String::from("/items/*/updated_at"),
                String::from(".items[].nonce"),
                String::from("**/etag"),
                String::from("ignored_src"),
            ],
            ..DiffOptions::default()
        };
        let tape_ops = diff_tapes(&ta, &tb, &opts).unwrap();
        let val_ops = diff_values(&va, &vb, &opts).unwrap();
        assert_eq!(tape_ops, val_ops);
        assert_eq!(
            tape_ops,
            vec![
                DiffOp::Replace {
                    path: String::from("/meta/ver"),
                    old_value: Some(DiffValue::Int(1)),
                    value: DiffValue::Int(2),
                },
                DiffOp::Replace {
                    path: String::from("/items/1/name"),
                    old_value: Some(DiffValue::String(String::from("beta"))),
                    value: DiffValue::String(String::from("BETA")),
                },
                DiffOp::Add {
                    path: String::from("/kept_dst"),
                    value: DiffValue::String(String::from("SHARED_PAYLOAD")),
                },
            ]
        );

        // Root ignore suppresses all ops including empty-left tape add.
        let root_ign = DiffOptions {
            ignore_paths: vec![String::new()],
            ..DiffOptions::default()
        };
        assert!(diff_tapes(&ta, &tb, &root_ign).unwrap().is_empty());
        assert!(diff_values(&va, &vb, &root_ign).unwrap().is_empty());
        assert!(
            diff_tapes(&crate::model::TreeTape::new(b""), &tb, &root_ign)
                .unwrap()
                .is_empty()
        );
        assert!(
            diff_tapes(&ta, &crate::model::TreeTape::new(b""), &root_ign)
                .unwrap()
                .is_empty()
        );
    }

    #[test]
    fn collapse_cross_moves_stays_linear_on_duplicate_values() {
        let n = if cfg!(miri) {
            super::CROSS_MOVE_BUCKET_CAP + 1
        } else {
            5_000
        };
        let mut a = String::from("{");
        let mut b = String::from("{");
        for i in 0..n {
            if i > 0 {
                a.push(',');
                b.push(',');
            }
            let _ = core::fmt::Write::write_fmt(&mut a, format_args!("\"old_{i}\":\"SAME\""));
            let _ = core::fmt::Write::write_fmt(&mut b, format_args!("\"new_{i}\":\"SAME\""));
        }
        a.push('}');
        b.push('}');
        let ta = build(a.as_bytes()).unwrap();
        let tb = build(b.as_bytes()).unwrap();
        let ops = diff_tapes(&ta, &tb, &DiffOptions::default()).unwrap();
        assert_eq!(ops.len(), n * 2);
    }

    #[test]
    fn diff_tapes_preserves_bigint_precision() {
        let ta = build(b"18446744073709551616").unwrap();
        let tb = build(b"18446744073709551617").unwrap();
        let ops = diff_tapes(&ta, &tb, &DiffOptions::default()).unwrap();
        assert!(!ops.is_empty(), "distinct bigints must produce a diff op");
        assert_eq!(
            ops,
            vec![DiffOp::Replace {
                path: String::new(),
                old_value: Some(DiffValue::Decimal(String::from("18446744073709551616"))),
                value: DiffValue::Decimal(String::from("18446744073709551617")),
            }]
        );
        // Verify strict JSON Patch serialization emits raw numbers, not strings.
        let json = super::diff_to_json_patch(&ops).unwrap();
        assert!(json.contains("18446744073709551617"), "{json}");
        assert!(!json.contains("\"18446744073709551617\""), "{json}");

        let tc = build(b"18446744073709552000").unwrap();
        let ops_round = diff_tapes(&tc, &ta, &DiffOptions::default()).unwrap();
        assert!(
            !ops_round.is_empty(),
            "distinct large integers that round to the same f64 must produce a diff op"
        );
        assert_eq!(
            ops_round,
            vec![DiffOp::Replace {
                path: String::new(),
                old_value: Some(DiffValue::Decimal(String::from("18446744073709552000"))),
                value: DiffValue::Decimal(String::from("18446744073709551616")),
            }]
        );

        let td = build(b"18446744073709552e3").unwrap();
        let ops_sci = diff_tapes(&td, &ta, &DiffOptions::default()).unwrap();
        assert!(
            !ops_sci.is_empty(),
            "scientific notation integer rounding to 2^64 must stay distinct from 2^64"
        );
    }
}
