//! Cross-boundary SQL pushdown across pure `~jq`/`~jsonpath` embeds under [`EvalDialect::Sql3vl`].

use alloc::collections::{BTreeMap, BTreeSet};
use alloc::string::String;
use alloc::{vec, vec::Vec};

use crate::ir::{
    BinaryOp, BuiltinId, ColId, EvalDialect, ExprArena, ExprId, ExprNode, PlanArena, PlanId,
    PlanOp, UnaryOp,
};
use crate::model::columnar::{CmpOp, LogicalType, PredicateOp, ScalarValue, ScanPredicate};

type Path = Vec<String>;

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub(crate) struct CrossBoundaryStats {
    pub(crate) embed_predicates_pushed: usize,
    pub(crate) embed_scans_pruned: usize,
}

enum Embed {
    Id,
    Field(Path),
    Obj(Vec<(String, Path)>),
}

fn uniq<T: PartialEq>(xs: &mut Vec<T>, x: T) -> bool {
    (!xs.contains(&x)).then(|| xs.push(x)).is_some()
}

fn is_id(s: &str) -> bool {
    let b = s.as_bytes();
    let h = b
        .first()
        .is_some_and(|&f| f == b'_' || f.is_ascii_alphabetic());
    h && b.iter().all(|&c| c == b'_' || c.is_ascii_alphanumeric())
}

fn parse_path(mut s: &str, jp: bool) -> Option<Path> {
    s = s.trim();
    if !jp {
        return s
            .strip_prefix('.')?
            .split('.')
            .map(|p| is_id(p).then(|| p.into()))
            .collect();
    }
    let mut out = Vec::new();
    while !s.is_empty() {
        let (k, r) = if let Some(r) = s.strip_prefix('.') {
            let e = r.find(['.', '[']).unwrap_or(r.len());
            (is_id(&r[..e]).then_some(&r[..e])?, &r[e..])
        } else {
            let r = s.strip_prefix("['").or_else(|| s.strip_prefix("[\""))?;
            let q = s.as_bytes()[1] as char;
            let (k, r) = r.split_once(']')?;
            (
                k.strip_suffix(q)
                    .filter(|k| !k.is_empty() && !k.contains(['\\', q]))?,
                r,
            )
        };
        out.push(k.into());
        s = r;
    }
    (!out.is_empty()).then_some(out)
}

fn parse_embed(lang: &str, body: &str) -> Option<(bool, Embed)> {
    let (base, mode) = lang.split_once(':').unwrap_or((lang, ""));
    let t = body.trim();
    (!mode.eq_ignore_ascii_case("text")).then_some(())?;
    if base.eq_ignore_ascii_case("jsonpath") {
        let r = t.strip_prefix('$')?;
        let e = if r.is_empty() {
            Embed::Id
        } else {
            Embed::Field(parse_path(r, true)?)
        };
        return Some((true, e));
    }
    base.eq_ignore_ascii_case("jq").then_some(())?;
    if t == "." {
        return Some((false, Embed::Id));
    }
    let Some(inner) = t.strip_prefix('{').and_then(|x| x.strip_suffix('}')) else {
        return Some((false, Embed::Field(parse_path(t, false)?)));
    };
    let mut fs: Vec<(String, Path)> = Vec::new();
    for part in inner.split(',') {
        let (k, pr) = part
            .split_once(':')
            .map_or((part.trim(), None), |(a, b)| (a.trim(), Some(b)));
        (is_id(k) && !fs.iter().any(|(a, _)| a == k)).then_some(())?;
        let p = pr.map_or_else(|| Some(vec![k.into()]), |r| parse_path(r, false))?;
        fs.push((k.into(), p));
    }
    (!fs.is_empty()).then_some((false, Embed::Obj(fs)))
}

fn path_of(a: &ExprArena, id: ExprId) -> Option<(usize, Path)> {
    match a.node(id)? {
        ExprNode::Col(ColId(c)) => Some((c as usize, Vec::new())),
        ExprNode::PathGet(b, s, n) => {
            let (c, mut p) = path_of(a, b)?;
            for &y in a.path(s, n) {
                p.push(a.sym(y)?.into());
            }
            Some((c, p))
        }
        _ => None,
    }
}

fn walk_expr(a: &ExprArena, id: ExprId, f: &mut impl FnMut(usize, &[String])) {
    match path_of(a, id) {
        Some((c, p)) => f(c, &p),
        None => a.for_each_child(id, |ch| walk_expr(a, ch, f)),
    }
}

fn pred_of(a: &ExprArena, id: ExprId, nul: bool) -> Option<(usize, Path, PredicateOp)> {
    use {BinaryOp as B, CmpOp as C, PredicateOp as P};
    let lit = |e| match a.node(e)? {
        ExprNode::Lit(i) => {
            let v = a.lit(i)?;
            (!v.is_null_or_absent() && !matches!(v, ScalarValue::Float64(f) if f.is_nan()))
                .then(|| v.clone())
        }
        _ => None,
    };
    match a.node(id)? {
        ExprNode::Binary(op, l, r) => {
            let (t, v, fl) = match (path_of(a, l), lit(r)) {
                (Some(t), Some(v)) => (t, v, false),
                _ => (path_of(a, r)?, lit(l)?, true),
            };
            let k = match (op, fl) {
                (B::Eq, _) => C::Eq,
                (B::Ne, _) => C::Ne,
                (B::Lt, false) | (B::Gt, true) => C::Lt,
                (B::Le, false) | (B::Ge, true) => C::Le,
                (B::Gt, false) | (B::Lt, true) => C::Gt,
                (B::Ge, false) | (B::Le, true) => C::Ge,
                _ => return None,
            };
            Some((t.0, t.1, P::Cmp(k, v)))
        }
        ExprNode::Between(x, lo, hi, li, hi_i) => {
            let (t, a0, a1) = (path_of(a, x)?, lit(lo)?, lit(hi)?);
            let op = P::Between {
                lo: a0,
                hi: a1,
                lo_inclusive: li,
                hi_inclusive: hi_i,
            };
            Some((t.0, t.1, op))
        }
        ExprNode::Unary(UnaryOp::IsNotNull, x) => path_of(a, x).map(|(c, p)| (c, p, P::IsNotNull)),
        ExprNode::Unary(UnaryOp::IsNull, x) if nul => path_of(a, x).map(|(c, p)| (c, p, P::IsNull)),
        ExprNode::Call(BuiltinId::StartsWith, s, 2) => {
            let g = a.args(s, 2);
            let (c, p) = path_of(a, g[0])?;
            let ScalarValue::Utf8(pfx) = lit(g[1])? else {
                return None;
            };
            Some((c, p, P::Prefix(pfx)))
        }
        _ => None,
    }
}

fn compat(ty: &LogicalType, op: &PredicateOp) -> bool {
    use {LogicalType as L, ScalarValue as S};
    let t = ty.unwrap_dict();
    let sc = |v: &S| match (t, v) {
        (L::Bool, S::Bool(_)) | (L::Utf8, S::Utf8(_)) | (L::Date32, S::Date32(_)) => true,
        (L::Int32 | L::Int64 | L::UInt64, S::Int32(_) | S::Int64(_) | S::UInt64(_)) => true,
        (L::Float64, S::Float64(_) | S::Int32(_) | S::Int64(_) | S::UInt64(_)) => true,
        _ => matches!(
            (t, v),
            (L::Binary, S::Binary(_)) | (L::Timestamp64 { .. }, S::Timestamp64 { .. })
        ),
    };
    match op {
        PredicateOp::IsNotNull | PredicateOp::IsNull => {
            !matches!(t, L::Variant | L::Struct(_) | L::List(_))
        }
        PredicateOp::Cmp(_, v) => sc(v),
        PredicateOp::Between { lo, hi, .. } => sc(lo) && sc(hi),
        PredicateOp::Prefix(_) => matches!(t, L::Utf8),
        _ => false,
    }
}

fn optimize_embed(
    plan: &mut PlanArena,
    eid: PlanId,
    refs: &BTreeMap<PlanId, usize>,
    par: &BTreeMap<PlanId, Vec<PlanId>>,
    st: &mut CrossBoundaryStats,
) -> Option<()> {
    let en = plan.node(eid)?.clone();
    let PlanOp::Embed {
        input: Some(sid),
        lang,
        body,
    } = &en.op
    else {
        return None;
    };
    let (jp, ek) = parse_embed(lang, body)?;
    let sn = plan.node(*sid)?.clone();
    let PlanOp::Scan { limit, .. } = sn.op else {
        return None;
    };
    let orig = sn.output_schema.len();
    (orig > 0).then_some(())?;

    let (mut keys, mut whole, mut cur) = (BTreeSet::new(), false, eid);
    let (mut pmap, mut preds) = (None::<&[ExprId]>, Vec::new());
    while let Some([p]) = par.get(&cur).map(Vec::as_slice) {
        let (pn, a) = (plan.node(*p)?, plan.exprs());
        let es: &[ExprId] = match &pn.op {
            PlanOp::Filter { predicate, .. } => core::slice::from_ref(predicate),
            PlanOp::Project { exprs, .. } if pmap.is_none() => exprs,
            _ => break,
        };
        let unpacked = en.output_schema.len() > 1;
        if pmap.is_none() {
            for &e in es {
                walk_expr(a, e, &mut |c, s| {
                    if unpacked {
                        match en
                            .output_names
                            .get(c)
                            .filter(|n| !n.is_empty() && *n != "value")
                        {
                            Some(nm) => _ = keys.insert(nm.clone()),
                            None => whole = true,
                        }
                    } else if c == 0
                        && let [k, ..] = s
                    {
                        _ = keys.insert(k.clone());
                    } else {
                        whole = true;
                    }
                });
            }
        }
        match pn.op {
            PlanOp::Filter { predicate, .. }
                if pn.dialect == EvalDialect::Sql3vl && limit.is_none() =>
            {
                let mut cs = Vec::new();
                a.split_and(predicate, &mut cs);
                for c in cs {
                    let Some((rc, rp, op)) = pred_of(a, c, false) else {
                        continue;
                    };
                    let (ec, ep) = match pmap {
                        Some(ex) => {
                            let Some((bc, mut bp)) = ex.get(rc).and_then(|&e| path_of(a, e)) else {
                                continue;
                            };
                            bp.extend(rp);
                            (bc, bp)
                        }
                        None => (rc, rp),
                    };
                    preds.push((ec, ep, op));
                }
            }
            PlanOp::Project { .. } => pmap = Some(es),
            _ => {}
        }
        cur = *p;
    }
    whole |= pmap.is_none();

    let unpacked = en.output_schema.len() > 1;
    for (ec, ep, op) in preds {
        let mut full = match &ek {
            Embed::Id if unpacked => {
                let Some(k) = en.output_names.get(ec).filter(|n| !n.is_empty()) else {
                    continue;
                };
                let mut v = Vec::with_capacity(1 + ep.len());
                v.push(k.clone());
                v.extend(ep);
                v
            }
            Embed::Id if !ep.is_empty() => ep,
            Embed::Field(p) if ec == 0 => [p.as_slice(), &ep].concat(),
            Embed::Obj(fs) if unpacked => {
                let Some(k) = en.output_names.get(ec).filter(|n| !n.is_empty()) else {
                    continue;
                };
                let Some((_, src)) = fs.iter().find(|(a, _)| a == k) else {
                    continue;
                };
                [src.as_slice(), ep.as_slice()].concat()
            }
            Embed::Obj(fs) if ec == 0 => {
                let Some(k) = ep.first() else {
                    continue;
                };
                let Some((_, src)) = fs.iter().find(|(a, _)| a == k) else {
                    continue;
                };
                [src.as_slice(), &ep[1..]].concat()
            }
            _ => continue,
        };
        let (sc, rem) = if jp {
            (0, full)
        } else if orig >= 2 {
            let Some(i) = sn.output_names.iter().position(|n| n == &full[0]) else {
                continue;
            };
            (i, full.split_off(1))
        } else {
            continue;
        };
        if rem.is_empty() && compat(&sn.output_schema[sc], &op) {
            let PlanOp::Scan {
                pushed_predicates: pp,
                ..
            } = &mut plan.node_mut(*sid)?.op
            else {
                continue;
            };
            if uniq(pp, ScanPredicate { col: sc, op }) {
                st.embed_predicates_pushed += 1;
            }
        }
    }

    (refs.get(sid) == Some(&1)).then_some(())?;
    let mut need = BTreeSet::new();
    if jp {
        need.insert(0);
    } else if orig >= 2 {
        let rf: Vec<Path> = match &ek {
            Embed::Field(p) => vec![p.clone()],
            Embed::Obj(fs) if whole || keys.is_empty() => {
                fs.iter().map(|(_, p)| p.clone()).collect()
            }
            Embed::Obj(fs) => keys
                .iter()
                .map(|k| Some(fs.iter().find(|(a, _)| a == k)?.1.clone()))
                .collect::<Option<_>>()?,
            Embed::Id if !whole && !keys.is_empty() => {
                keys.iter().map(|k| vec![k.clone()]).collect()
            }
            Embed::Id => return None,
        };
        for p in &rf {
            need.insert(sn.output_names.iter().position(|n| n == &p[0])?);
        }
        if need.len() == 1 {
            need.extend((0..orig).find(|i| !need.contains(i)));
        }
    } else {
        return None;
    }
    if let PlanOp::Scan {
        pushed_predicates: pp,
        ..
    } = &plan.node(*sid)?.op
    {
        need.extend(pp.iter().map(|sp| sp.col));
    }
    (!need.is_empty() && need.len() < orig).then_some(())?;
    let kept: Vec<usize> = need.into_iter().collect();
    let mut remap = vec![0usize; orig];
    for (ni, &oi) in kept.iter().enumerate() {
        remap[oi] = ni;
    }
    let n = plan.node_mut(*sid)?;
    let PlanOp::Scan {
        projection: pr,
        pushed_predicates: pp,
        ..
    } = &mut n.op
    else {
        return None;
    };
    *pr = Some(match pr.take() {
        Some(old) => kept.iter().map(|&k| old[k]).collect(),
        None => kept.clone(),
    });
    for sp in pp {
        sp.col = remap[sp.col];
    }
    n.output_schema = kept.iter().map(|&k| n.output_schema[k].clone()).collect();
    n.output_names = kept
        .iter()
        .filter_map(|&k| n.output_names.get(k).cloned())
        .collect();
    st.embed_scans_pruned += 1;
    Some(())
}

pub(crate) fn optimize_cross_boundary_plan(plan: &mut PlanArena) -> CrossBoundaryStats {
    let mut stats = CrossBoundaryStats::default();
    let Some(root) = plan.root() else {
        return stats;
    };
    let (mut vis, mut refs, mut par, mut ord, mut st) = (
        BTreeSet::new(),
        BTreeMap::new(),
        BTreeMap::<PlanId, Vec<PlanId>>::new(),
        Vec::new(),
        vec![root],
    );
    while let Some(id) = st.pop() {
        *refs.entry(id).or_insert(0) += 1;
        if !vis.insert(id) {
            continue;
        }
        ord.push(id);
        if let Some(n) = plan.node(id) {
            n.op.for_each_child(|c| {
                par.entry(c).or_default().push(id);
                st.push(c);
            });
        }
    }
    for &eid in &ord {
        _ = optimize_embed(plan, eid, &refs, &par, &mut stats);
    }
    stats
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ir::ScanSourceId;

    fn mk_scan(plan: &mut PlanArena, name: &str, cols: &[(&str, LogicalType)]) -> PlanId {
        plan.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Scan {
                source: ScanSourceId::Named(String::from(name)),
                projection: None,
                pushed_predicates: Vec::new(),
                limit: None,
            },
            cols.iter().map(|(_, t)| t.clone()).collect(),
            cols.iter().map(|(n, _)| String::from(*n)).collect(),
        )
    }

    #[test]
    fn pushes_predicates_and_prunes_cols_across_passthrough_jq_embed() {
        let mut p = PlanArena::new();
        let sc = mk_scan(
            &mut p,
            "t",
            &[
                ("a", LogicalType::Int64),
                ("b", LogicalType::Int64),
                ("c", LogicalType::Utf8),
                ("d", LogicalType::Utf8),
            ],
        );
        let emb = p.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Embed {
                input: Some(sc),
                lang: "jq".into(),
                body: ".".into(),
            },
            vec![LogicalType::Variant],
            vec!["value".into()],
        );
        let e = p.exprs_mut();
        let v = e.col(ColId(0));
        let (sa, sb) = (e.intern_sym("a"), e.intern_sym("b"));
        let (va, vb) = (e.path_get(v, &[sa]), e.path_get(v, &[sb]));
        let ten = e.lit_expr(ScalarValue::Int64(10));
        let pred = e.binary(BinaryOp::Gt, va, ten);
        let flt = p.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Filter {
                input: emb,
                predicate: pred,
            },
            vec![LogicalType::Variant],
            vec!["value".into()],
        );
        p.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Project {
                input: flt,
                exprs: vec![va, vb],
            },
            vec![LogicalType::Variant, LogicalType::Variant],
            vec!["a".into(), "b".into()],
        );

        let stats = p.optimize_cross_boundary();
        assert_eq!(stats.embed_predicates_pushed, 1);
        assert_eq!(stats.embed_scans_pruned, 1);
        let PlanOp::Scan {
            projection,
            pushed_predicates,
            ..
        } = &p.node(sc).unwrap().op
        else {
            panic!()
        };
        assert_eq!(projection.as_deref(), Some(&[0, 1][..]));
        assert_eq!(
            pushed_predicates,
            &vec![ScanPredicate {
                col: 0,
                op: PredicateOp::Cmp(CmpOp::Gt, ScalarValue::Int64(10))
            }]
        );
    }

    #[test]
    fn pushes_across_jq_object_project_and_preserves_row_as_obj_guard() {
        let mut p = PlanArena::new();
        let sc = mk_scan(
            &mut p,
            "users",
            &[
                ("id", LogicalType::Int64),
                ("age", LogicalType::Int64),
                ("bio", LogicalType::Utf8),
                ("blob", LogicalType::Binary),
            ],
        );
        let emb = p.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Embed {
                input: Some(sc),
                lang: "jq".into(),
                body: "{years: .age}".into(),
            },
            vec![LogicalType::Variant],
            vec!["value".into()],
        );
        let e = p.exprs_mut();
        let v = e.col(ColId(0));
        let sy = e.intern_sym("years");
        let vy = e.path_get(v, &[sy]);
        let l21 = e.lit_expr(ScalarValue::Int64(21));
        let pred = e.binary(BinaryOp::Ge, vy, l21);
        p.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Filter {
                input: emb,
                predicate: pred,
            },
            vec![LogicalType::Variant],
            vec!["value".into()],
        );

        let stats = p.optimize_cross_boundary();
        assert_eq!(stats.embed_predicates_pushed, 1);
        assert_eq!(stats.embed_scans_pruned, 1);
        let PlanOp::Scan {
            projection,
            pushed_predicates,
            ..
        } = &p.node(sc).unwrap().op
        else {
            panic!()
        };
        assert_eq!(projection.as_deref(), Some(&[0, 1][..]));
        assert_eq!(
            pushed_predicates,
            &vec![ScanPredicate {
                col: 1,
                op: PredicateOp::Cmp(CmpOp::Ge, ScalarValue::Int64(21))
            }]
        );
    }

    #[test]
    fn pushes_across_jsonpath_embed_and_prunes_unused_cols() {
        let mut p = PlanArena::new();
        let sc = mk_scan(
            &mut p,
            "docs",
            &[
                ("payload", LogicalType::Utf8),
                ("extra_a", LogicalType::Utf8),
                ("extra_b", LogicalType::Int64),
            ],
        );
        let emb = p.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Embed {
                input: Some(sc),
                lang: "jsonpath".into(),
                body: "$.user.age".into(),
            },
            vec![LogicalType::Variant],
            vec!["value".into()],
        );
        let e = p.exprs_mut();
        let (c0, l18) = (e.col(ColId(0)), e.lit_expr(ScalarValue::Int64(18)));
        let pred = e.binary(BinaryOp::Ge, c0, l18);
        p.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Filter {
                input: emb,
                predicate: pred,
            },
            vec![LogicalType::Variant],
            vec!["value".into()],
        );

        let stats = p.optimize_cross_boundary();
        assert_eq!(stats.embed_predicates_pushed, 0);
        assert_eq!(stats.embed_scans_pruned, 1);
        let PlanOp::Scan { projection, .. } = &p.node(sc).unwrap().op else {
            panic!()
        };
        assert_eq!(projection.as_deref(), Some(&[0][..]));
    }

    #[test]
    fn refuses_unsound_pushdown_for_impure_nonmonotonic_and_is_null_embeds() {
        for (lang, body) in [
            ("jq", ".a + 1"),
            ("jq", "now"),
            ("jq", ".[] | .a"),
            ("jq", "if .b > 0 then .a else 0 end"),
            ("jq:text", ".a"),
            ("jsonpath", "$..a"),
            ("jsonpath", "$.items[*].price"),
        ] {
            let mut p = PlanArena::new();
            let sc = mk_scan(
                &mut p,
                "t",
                &[
                    ("a", LogicalType::Int64),
                    ("b", LogicalType::Int64),
                    ("c", LogicalType::Utf8),
                ],
            );
            let emb = p.add_named_node(
                EvalDialect::Sql3vl,
                PlanOp::Embed {
                    input: Some(sc),
                    lang: lang.into(),
                    body: body.into(),
                },
                vec![LogicalType::Variant],
                vec!["value".into()],
            );
            let e = p.exprs_mut();
            let (c0, l10) = (e.col(ColId(0)), e.lit_expr(ScalarValue::Int64(10)));
            let pred = e.binary(BinaryOp::Gt, c0, l10);
            p.add_named_node(
                EvalDialect::Sql3vl,
                PlanOp::Filter {
                    input: emb,
                    predicate: pred,
                },
                vec![LogicalType::Variant],
                vec!["value".into()],
            );
            let stats = p.optimize_cross_boundary();
            assert_eq!(stats.embed_predicates_pushed, 0, "{lang}:{body}");
            assert_eq!(stats.embed_scans_pruned, 0, "{lang}:{body}");
            let PlanOp::Scan {
                projection,
                pushed_predicates,
                ..
            } = &p.node(sc).unwrap().op
            else {
                panic!()
            };
            assert!(
                projection.is_none() && pushed_predicates.is_empty(),
                "{lang}:{body}"
            );
        }

        let mut p = PlanArena::new();
        let sc = mk_scan(
            &mut p,
            "t",
            &[("a", LogicalType::Int64), ("b", LogicalType::Int64)],
        );
        let emb = p.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Embed {
                input: Some(sc),
                lang: "jq".into(),
                body: ".a".into(),
            },
            vec![LogicalType::Variant],
            vec!["value".into()],
        );
        let c0 = p.exprs_mut().col(ColId(0));
        let pred = p.exprs_mut().unary(UnaryOp::IsNull, c0);
        p.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Filter {
                input: emb,
                predicate: pred,
            },
            vec![LogicalType::Variant],
            vec!["value".into()],
        );
        assert_eq!(p.optimize_cross_boundary().embed_predicates_pushed, 0);
    }

    #[test]
    fn respects_scan_limit_and_pushes_through_project_above_embed() {
        let mut p = PlanArena::new();
        let sc = mk_scan(
            &mut p,
            "t",
            &[
                ("a", LogicalType::Int64),
                ("b", LogicalType::Int64),
                ("c", LogicalType::Utf8),
            ],
        );
        let emb = p.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Embed {
                input: Some(sc),
                lang: "jq".into(),
                body: ".".into(),
            },
            vec![LogicalType::Variant],
            vec!["value".into()],
        );
        let e = p.exprs_mut();
        let v = e.col(ColId(0));
        let (sa, sb) = (e.intern_sym("a"), e.intern_sym("b"));
        let (va, vb) = (e.path_get(v, &[sa]), e.path_get(v, &[sb]));
        let prj = p.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Project {
                input: emb,
                exprs: vec![va, vb],
            },
            vec![LogicalType::Variant, LogicalType::Variant],
            vec!["a".into(), "b".into()],
        );
        let e = p.exprs_mut();
        let (c0, l5) = (e.col(ColId(0)), e.lit_expr(ScalarValue::Int64(5)));
        let pred = e.binary(BinaryOp::Eq, c0, l5);
        p.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Filter {
                input: prj,
                predicate: pred,
            },
            vec![LogicalType::Variant, LogicalType::Variant],
            vec!["a".into(), "b".into()],
        );
        let stats = p.optimize_cross_boundary();
        assert_eq!(stats.embed_predicates_pushed, 1);
        assert_eq!(stats.embed_scans_pruned, 1);

        let mut p2 = PlanArena::new();
        let sc_lim = p2.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Scan {
                source: ScanSourceId::Named("limited".into()),
                projection: None,
                pushed_predicates: Vec::new(),
                limit: Some(5),
            },
            vec![LogicalType::Int64, LogicalType::Int64],
            vec!["a".into(), "b".into()],
        );
        let emb2 = p2.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Embed {
                input: Some(sc_lim),
                lang: "jq".into(),
                body: ".a".into(),
            },
            vec![LogicalType::Variant],
            vec!["value".into()],
        );
        let (c0, l1) = (
            p2.exprs_mut().col(ColId(0)),
            p2.exprs_mut().lit_expr(ScalarValue::Int64(1)),
        );
        let pred2 = p2.exprs_mut().binary(BinaryOp::Gt, c0, l1);
        p2.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Filter {
                input: emb2,
                predicate: pred2,
            },
            vec![LogicalType::Variant],
            vec!["value".into()],
        );
        assert_eq!(p2.optimize_cross_boundary().embed_predicates_pushed, 0);

        // 3. Single-column `Embed::Id` with custom output name `"doc"` must NOT treat `"doc"` as
        //    an unpacked field name when filtering on bare col 0.
        let mut p3 = PlanArena::new();
        let sc3 = p3.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Scan {
                source: ScanSourceId::Named("docs".into()),
                projection: None,
                pushed_predicates: Vec::new(),
                limit: None,
            },
            vec![LogicalType::Int64, LogicalType::Int64],
            vec!["doc".into(), "other".into()],
        );
        let emb3 = p3.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Embed {
                input: Some(sc3),
                lang: "jq".into(),
                body: ".".into(),
            },
            vec![LogicalType::Variant],
            vec!["doc".into()],
        );
        let (c0, l7) = (
            p3.exprs_mut().col(ColId(0)),
            p3.exprs_mut().lit_expr(ScalarValue::Int64(7)),
        );
        let pred3 = p3.exprs_mut().binary(BinaryOp::Eq, c0, l7);
        p3.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Filter {
                input: emb3,
                predicate: pred3,
            },
            vec![LogicalType::Variant],
            vec!["doc".into()],
        );
        assert_eq!(
            p3.optimize_cross_boundary().embed_predicates_pushed,
            0,
            "single-column Embed::Id must not interpret output_names[0] as unpacked key"
        );

        // 4. Multi-column `Embed::Obj` resolves `en.output_names[ec]` (`u = 5` -> `user_id = 5`).
        let mut p4 = PlanArena::new();
        let sc4 = p4.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Scan {
                source: ScanSourceId::Named("events".into()),
                projection: None,
                pushed_predicates: Vec::new(),
                limit: None,
            },
            vec![LogicalType::Int64, LogicalType::Int64],
            vec!["user_id".into(), "x".into()],
        );
        let emb4 = p4.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Embed {
                input: Some(sc4),
                lang: "jq".into(),
                body: "{u: .user_id, x: .x}".into(),
            },
            vec![LogicalType::Int64, LogicalType::Int64],
            vec!["u".into(), "x".into()],
        );
        let (c0, l5) = {
            let e = p4.exprs_mut();
            (e.col(ColId(0)), e.lit_expr(ScalarValue::Int64(5)))
        };
        let pred4 = p4.exprs_mut().binary(BinaryOp::Eq, c0, l5);
        p4.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Filter {
                input: emb4,
                predicate: pred4,
            },
            vec![LogicalType::Int64, LogicalType::Int64],
            vec!["u".into(), "x".into()],
        );
        let st4 = p4.optimize_cross_boundary();
        assert_eq!(st4.embed_predicates_pushed, 1);
        let PlanOp::Scan {
            pushed_predicates, ..
        } = &p4.node(sc4).unwrap().op
        else {
            panic!()
        };
        assert_eq!(
            pushed_predicates,
            &vec![ScanPredicate {
                col: 0,
                op: PredicateOp::Cmp(CmpOp::Eq, ScalarValue::Int64(5))
            }]
        );
    }
}
