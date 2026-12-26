//! Zero-copy `TreeTape`-vs-`TreeTape` structural diff with memoized hashing and lazy values.

#![forbid(unsafe_code)]

use alloc::{borrow::Cow, string::String, vec, vec::Vec};

use super::{
    DiffError, DiffOp, DiffOptions, DiffValue, GOLDEN_SEED, HASH_TAG_ARR, HASH_TAG_BOOL,
    HASH_TAG_NULL, HASH_TAG_NUM, HASH_TAG_OBJ, HASH_TAG_STR, IndexTable, from_tape_depth,
    semantic::{ArrPair, DiffBackend, DiffCtx, diff_seed},
};
use crate::model::{
    Node, NodeKind, SPAN_OFFSET_MASK, TreeTape,
    columnar::hash::{hash_bytes, mersenne_residue_i64, mersenne_residue_u64, mix64},
    node_flags,
};

const SMALL_OBJ: usize = 16;
type ObjEntry = (usize, usize, u64);

#[inline(always)]
fn bytes_eq(a: &[u8], b: &[u8]) -> bool {
    let n = a.len();
    n == b.len()
        && match n {
            0 => true,
            1..=3 => a[0] == b[0] && a[n >> 1] == b[n >> 1] && a[n - 1] == b[n - 1],
            4..=8 => a[..4] == b[..4] && a[n - 4..] == b[n - 4..],
            9..=16 => a[..8] == b[..8] && a[n - 8..] == b[n - 8..],
            _ => a == b,
        }
}

#[derive(Clone, Copy)]
struct Tv<'a>(&'a TreeTape<'a>, usize);

impl<'a> Tv<'a> {
    #[inline(always)]
    fn end(self, i: usize) -> usize {
        self.0.next_sibling(i).min(self.0.nodes().len())
    }
    #[inline(always)]
    fn raw(self, n: Node) -> &'a [u8] {
        if self.0.arena().is_empty() && (n.flags() & node_flags::IN_ARENA) == 0 {
            let s = (n.lo() & SPAN_OFFSET_MASK) as usize;
            s.checked_add(n.n() as usize)
                .and_then(|e| self.0.src().get(s..e))
        } else {
            self.0.raw_bytes(n)
        }
        .unwrap_or(&[])
    }
    #[inline(always)]
    fn fast_str(self, n: Node) -> Option<&'a [u8]> {
        let m = node_flags::NEEDS_DECODE | node_flags::PURE_ASCII;
        (n.kind() == Some(NodeKind::String) && (n.flags() & m) == node_flags::PURE_ASCII)
            .then(|| self.raw(n))
    }
    #[inline]
    fn val(self, i: usize, d: usize) -> Result<DiffValue, DiffError> {
        from_tape_depth(self.0, i, d, self.1).map_err(|()| DiffError::DepthExceeded)
    }
    #[inline]
    fn dv(self, i: usize) -> DiffValue {
        self.val(i, 0).unwrap_or(DiffValue::Null)
    }
    #[inline]
    fn key(self, ki: usize) -> Cow<'a, [u8]> {
        match self.fast_str(self.0.nodes()[ki]) {
            Some(b) => Cow::Borrowed(b),
            None => Cow::Owned(self.dv(ki).to_key_string().into_bytes()),
        }
    }
    #[inline]
    fn find(self, k: &[u8], h: u64, e: &[ObjEntry], t: Option<&IndexTable>) -> Option<usize> {
        t.map_or_else(
            || {
                e.iter()
                    .position(|&(k2, _, h2)| h2 == h && bytes_eq(k, &self.key(k2)))
            },
            |t| t.get(h, |p| bytes_eq(k, &self.key(e[p].0))),
        )
    }
    fn elems(self, idx: usize) -> Vec<usize> {
        let (end, mut c) = (self.end(idx), idx + 1);
        let mut out = Vec::with_capacity(self.0.container_len(idx as u32).unwrap_or(0) as usize);
        while c < end {
            out.push(c);
            c = self.0.next_sibling(c);
        }
        out
    }
    fn obj_entries(self, obj: usize, seed: u64) -> (Vec<ObjEntry>, Option<IndexTable>) {
        let (end, mut ki) = (self.end(obj), obj + 1);
        let mut raw = Vec::with_capacity(self.0.container_len(obj as u32).unwrap_or(0) as usize);
        while ki < end {
            let vi = self.0.next_sibling(ki);
            if vi < end {
                raw.push((ki, vi, hash_bytes(&self.key(ki), seed)));
            }
            ki = self.0.next_sibling(vi);
        }
        let mut len = 0;
        let mut tbl = (raw.len() > SMALL_OBJ).then(|| IndexTable::new(raw.len(), 0));
        for i in 0..raw.len() {
            let e = raw[i];
            if let Some(p) = self.find(&self.key(e.0), e.2, &raw[..len], tbl.as_ref()) {
                raw[p].1 = e.1;
            } else {
                raw[len] = e;
                let _ = tbl.as_mut().map(|t| t.insert_unique(len, e.2, |_| false));
                len += 1;
            }
        }
        raw.truncate(len);
        (raw, tbl)
    }
    #[inline(always)]
    fn hash_scalar(self, idx: usize, n: Node, seed: u64) -> u64 {
        use NodeKind::*;
        if let Some(b) = self.fast_str(n) {
            return mix64(hash_bytes(b, seed) ^ HASH_TAG_STR);
        }
        match n.kind() {
            Some(Number) if (n.flags() & node_flags::INT_FAST) != 0 => {
                let r = self.raw(n);
                let (neg, d) = r.strip_prefix(b"-").map_or((false, r), |d| (true, d));
                if !d.is_empty() && d.iter().all(|&b| b.is_ascii_digit()) {
                    let v = d.iter().fold(0i64, |a, &b| {
                        a.wrapping_mul(10).wrapping_add(i64::from(b - b'0'))
                    });
                    mix64(
                        mersenne_residue_i64(if neg { v.wrapping_neg() } else { v })
                            ^ seed
                            ^ HASH_TAG_NUM,
                    )
                } else {
                    self.dv(idx).content_hash(seed)
                }
            }
            Some(Null) => mix64(seed ^ HASH_TAG_NULL),
            Some(False | True) => mix64(u64::from(n.kind() == Some(True)) ^ seed ^ HASH_TAG_BOOL),
            Some(Int) => mix64(mersenne_residue_i64(n.lo() as i64) ^ seed ^ HASH_TAG_NUM),
            Some(Uint) => mix64(mersenne_residue_u64(n.lo()) ^ seed ^ HASH_TAG_NUM),
            _ => self.dv(idx).content_hash(seed),
        }
    }
    #[inline]
    fn flat_eq(self, ia: usize, o: Self, ib: usize) -> bool {
        use NodeKind::*;
        let (a, b) = (self.0.nodes(), o.0.nodes());
        let (x0, y0) = (a[ia], b[ib]);
        let n = if x0.is_container() {
            x0.n().max(1) as usize
        } else {
            1
        };
        let (Some(sa), Some(sb)) = (
            ia.checked_add(n).and_then(|e| a.get(ia..e)),
            ib.checked_add(n).and_then(|e| b.get(ib..e)),
        ) else {
            return false;
        };
        x0.kind() == y0.kind()
            && (!x0.is_container() || x0.n() == y0.n())
            && sa.iter().zip(sb).all(|(&x, &y)| {
                let dec = ((x.flags() | y.flags()) & node_flags::NEEDS_DECODE) != 0;
                x.kind() == y.kind()
                    && x.role() == y.role()
                    && match x.kind() {
                        Some(Array | Object) => x.n() == y.n(),
                        Some(Null | False | True) => true,
                        Some(Int | Uint) => x.lo() == y.lo(),
                        Some(String) if dec => false,
                        Some(String | Number | Bytes | Text | Attr) => {
                            x.n() == y.n() && bytes_eq(self.raw(x), o.raw(y))
                        }
                        _ => false,
                    }
            })
    }
}

enum HashFrame {
    Arr(usize, usize, usize, u64, u64),
    Obj(usize, usize, usize, usize, Option<(usize, u64)>),
}

struct Hasher<'a>(Tv<'a>, u64, Vec<u64>, Vec<(usize, u64, u64)>);

impl Hasher<'_> {
    fn hash_root(&mut self, root_idx: usize) -> Result<Option<u64>, DiffError> {
        use NodeKind::*;
        let (tv, seed) = (self.0, self.1);
        let nodes = tv.0.nodes();
        let (mut stack, mut next_node, mut finished_hash) = (Vec::new(), Some(root_idx), None);

        loop {
            if let Some(idx) = next_node.take() {
                if stack.len() > tv.1 {
                    return Err(DiffError::DepthExceeded);
                }
                let n = nodes[idx];
                if !n.is_container() {
                    let h = tv.hash_scalar(idx, n, seed);
                    self.2[idx] = h;
                    finished_hash = Some(h);
                    continue;
                }
                let end = tv.end(idx);
                match n.kind() {
                    Some(Document | Element) => return Ok(None),
                    Some(Array) => stack.push(HashFrame::Arr(
                        idx,
                        end,
                        idx + 1,
                        mix64(seed ^ HASH_TAG_ARR),
                        0,
                    )),
                    Some(Object) => {
                        stack.push(HashFrame::Obj(idx, end, idx + 1, self.3.len(), None))
                    }
                    _ => {
                        let h = tv.hash_scalar(idx, n, seed);
                        self.2[idx] = h;
                        finished_hash = Some(h);
                    }
                }
                continue;
            }

            let child_depth = stack.len();
            match stack.last_mut() {
                None => return Ok(finished_hash),
                Some(HashFrame::Arr(idx, end, cur, acc, cnt)) => {
                    let mut vh = finished_hash.take();
                    loop {
                        if let Some(h) = vh.take() {
                            *acc = mix64(acc.wrapping_add(h ^ cnt.wrapping_mul(GOLDEN_SEED)));
                            *cnt += 1;
                            *cur = tv.0.next_sibling(*cur);
                        }
                        if *cur >= *end {
                            let h = mix64(*acc ^ *cnt);
                            self.2[*idx] = h;
                            stack.pop();
                            finished_hash = Some(h);
                            break;
                        }
                        let cn = nodes[*cur];
                        if cn.is_container() {
                            next_node = Some(*cur);
                            break;
                        }
                        if child_depth > tv.1 {
                            return Err(DiffError::DepthExceeded);
                        }
                        let h = tv.hash_scalar(*cur, cn, seed);
                        self.2[*cur] = h;
                        vh = Some(h);
                    }
                }
                Some(HashFrame::Obj(idx, end, ki, start, pending_key)) => {
                    if let Some(vh) = finished_hash.take() {
                        let (pki, kh) = pending_key.take().expect("pending object key");
                        self.3.push((pki, kh, mix64(kh ^ mix64(vh))));
                    }
                    while *ki < *end {
                        let cur_ki = *ki;
                        let vi = tv.0.next_sibling(cur_ki);
                        if vi >= *end {
                            *ki = *end;
                            break;
                        }
                        let kh = match tv.fast_str(nodes[cur_ki]) {
                            Some(b) => hash_bytes(b, seed),
                            None if matches!(nodes[cur_ki].kind(), Some(Document | Element)) => {
                                return Ok(None);
                            }
                            None => hash_bytes(
                                tv.val(cur_ki, child_depth)?.to_key_string().as_bytes(),
                                seed,
                            ),
                        };
                        *ki = tv.0.next_sibling(vi);
                        let vn = nodes[vi];
                        if vn.is_container() {
                            *pending_key = Some((cur_ki, kh));
                            next_node = Some(vi);
                            break;
                        }
                        if child_depth > tv.1 {
                            return Err(DiffError::DepthExceeded);
                        }
                        let vh = tv.hash_scalar(vi, vn, seed);
                        self.2[vi] = vh;
                        self.3.push((cur_ki, kh, mix64(kh ^ mix64(vh))));
                    }
                    if next_node.is_none() {
                        let (idx, start) = (*idx, *start);
                        let sl = &self.3[start..];
                        let (mut d, mut s) = (0u64, 0u64);
                        let mut tbl = (sl.len() > SMALL_OBJ).then(|| IndexTable::new(sl.len(), 0));
                        for (pos, &(eki, kh, c)) in sl.iter().enumerate().rev() {
                            let eq = |k2| bytes_eq(&tv.key(k2), &tv.key(eki));
                            let ok = tbl.as_mut().map_or_else(
                                || !sl[pos + 1..].iter().any(|&(k2, h2, _)| h2 == kh && eq(k2)),
                                |t| t.insert_unique(pos, kh, |p| eq(sl[p].0)),
                            );
                            if ok {
                                (d, s) = (d + 1, s.wrapping_add(c));
                            }
                        }
                        self.3.truncate(start);
                        let h = mix64(mix64(seed ^ HASH_TAG_OBJ ^ d).wrapping_add(s));
                        self.2[idx] = h;
                        stack.pop();
                        finished_hash = Some(h);
                    }
                }
            }
        }
    }
}

struct TapeBackend<'a>([Tv<'a>; 2], [&'a [u64]; 2], u64);

impl DiffBackend for TapeBackend<'_> {
    type Node = usize;

    #[inline]
    fn eq(&self, (ra, ia): (bool, usize), (rb, ib): (bool, usize)) -> bool {
        let (sa, sb) = (usize::from(ra), usize::from(rb));
        let (ta, tb) = (self.0[sa], self.0[sb]);
        (core::ptr::eq(ta.0, tb.0) && ia == ib)
            || (self.1[sa][ia] == self.1[sb][ib]
                && (ta.flat_eq(ia, tb, ib) || ta.dv(ia).semantically_eq(&tb.dv(ib))))
    }
    #[inline]
    fn hash(&self, right: bool, n: usize) -> u64 {
        self.1[usize::from(right)][n]
    }
    fn diff_container(
        ctx: &mut DiffCtx<'_, Self>,
        ia: usize,
        ib: usize,
        depth: usize,
    ) -> Result<ArrPair<usize>, DiffError> {
        let (tv, seed) = (ctx.b.0, ctx.b.2);
        match (tv[0].0.nodes()[ia].kind(), tv[1].0.nodes()[ib].kind()) {
            (Some(NodeKind::Object), Some(NodeKind::Object)) => {
                let ((ea, _), (eb, tb)) =
                    (tv[0].obj_entries(ia, seed), tv[1].obj_entries(ib, seed));
                let mut seen = vec![false; eb.len()];
                let ks = |b: &[u8]| String::from_utf8_lossy(b).into_owned();
                for (i, &(ka, va, kh)) in ea.iter().enumerate() {
                    let kb = tv[0].key(ka);
                    let jb = (i < eb.len() && eb[i].2 == kh && bytes_eq(&kb, &tv[1].key(eb[i].0)))
                        .then_some(i)
                        .or_else(|| tv[1].find(&kb, kh, &eb, tb.as_ref()));
                    if let Some(j) = jb {
                        seen[j] = true;
                        if !ctx.b.eq((false, va), (true, eb[j].1)) {
                            ctx.queue_child(ks(&kb), va, eb[j].1, depth);
                        }
                    } else {
                        ctx.queue_leaf(ks(&kb), false, va);
                    }
                }
                for (_, &(kb, vb, _)) in eb.iter().enumerate().filter(|(j, _)| !seen[*j]) {
                    ctx.queue_leaf(ks(&tv[1].key(kb)), true, vb);
                }
                Ok(None)
            }
            (Some(NodeKind::Array), Some(NodeKind::Array)) => {
                Ok(Some((tv[0].elems(ia), tv[1].elems(ib))))
            }
            _ => {
                ctx.push_replace(ia, ib);
                Ok(None)
            }
        }
    }
    fn key_field(&self, right: bool, obj: usize, key: &str) -> Option<usize> {
        let tv = self.0[usize::from(right)];
        let ns = tv.0.nodes();
        let (end, mut found, mut ki) = (tv.end(obj), None, obj + 1);
        while ns[obj].kind() == Some(NodeKind::Object) && ki < end {
            let vi = tv.0.next_sibling(ki);
            if vi < end && tv.key(ki).as_ref() == key.as_bytes() {
                found = Some(vi);
            }
            ki = tv.0.next_sibling(vi);
        }
        found.filter(|&vi| !matches!(ns[vi].kind(), Some(NodeKind::Array | NodeKind::Object)))
    }
    fn materialize(&self, right: bool, idx: usize) -> Result<DiffValue, DiffError> {
        self.0[usize::from(right)].val(idx, 0)
    }
}

pub(crate) fn diff_tapes_fast(
    a: &TreeTape<'_>,
    b: &TreeTape<'_>,
    opts: &DiffOptions<'_>,
) -> Result<Option<Vec<DiffOp>>, DiffError> {
    let seed = diff_seed(opts);
    let (ta, tb) = (Tv(a, opts.max_depth), Tv(b, opts.max_depth));
    let mut ha = Hasher(ta, seed, vec![0; a.nodes().len()], Vec::with_capacity(64));
    let mut hb = Hasher(tb, seed, vec![0; b.nodes().len()], Vec::with_capacity(64));
    if ha.hash_root(0)?.is_none() || hb.hash_root(0)?.is_none() {
        return Ok(None);
    }
    DiffCtx::run(TapeBackend([ta, tb], [&ha.2, &hb.2], seed), 0, 0, opts).map(Some)
}
