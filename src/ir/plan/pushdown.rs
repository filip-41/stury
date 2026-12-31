//! Cross-boundary SQL pushdown across pure `~jq`/`~jsonpath` embeds under [`EvalDialect::Sql3vl`].

use alloc::collections::{BTreeMap, BTreeSet};
use alloc::string::String;
use alloc::{vec, vec::Vec};

use crate::ir::{
    BuiltinId, ColId, EvalDialect, ExprArena, ExprId, ExprNode, PlanArena, PlanId, PlanOp, UnaryOp,
    is_ascii_ident as is_id,
};
use crate::model::columnar::{LogicalType, PredicateOp, ScalarValue, ScanPredicate};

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

fn pred_of(a: &ExprArena, id: ExprId) -> Option<(usize, Path, PredicateOp)> {
    use PredicateOp as P;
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
            let ((c, p), v, k) = match (path_of(a, l), lit(r)) {
                (Some(t), Some(v)) => (t, v, op.to_cmp_op()?),
                _ => (path_of(a, r)?, lit(l)?, op.flip_cmp()?),
            };
            Some((c, p, P::Cmp(k, v)))
        }
        ExprNode::Between(x, lo, hi, lo_inclusive, hi_inclusive) => {
            let ((c, p), lo, hi) = (path_of(a, x)?, lit(lo)?, lit(hi)?);
            Some((
                c,
                p,
                P::Between {
                    lo,
                    hi,
                    lo_inclusive,
                    hi_inclusive,
                },
            ))
        }
        ExprNode::Unary(UnaryOp::IsNotNull, x) => path_of(a, x).map(|(c, p)| (c, p, P::IsNotNull)),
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
                    let Some((rc, rp, op)) = pred_of(a, c) else {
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
        if rem.is_empty()
            && !matches!(
                sn.output_schema[sc].unwrap_dict(),
                LogicalType::Variant | LogicalType::Struct(_) | LogicalType::List(_)
            )
            && crate::ir::expr::predicate_op_compatible(&sn.output_schema[sc], &op, false)
        {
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
    plan.prune_scan_columns(*sid, need, true, false)?;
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
    use crate::ir::{BinaryOp, ScanSourceId};
    use crate::model::columnar::CmpOp;
    use LogicalType::{Binary, Int64, Utf8, Variant};

    fn add_named(p: &mut PlanArena, op: PlanOp, cols: &[(&str, LogicalType)]) -> PlanId {
        p.add_named_node(
            EvalDialect::Sql3vl,
            op,
            cols.iter().map(|(_, t)| t.clone()).collect(),
            cols.iter().map(|(n, _)| String::from(*n)).collect(),
        )
    }

    fn mk_scan(
        p: &mut PlanArena,
        name: &str,
        cols: &[(&str, LogicalType)],
        limit: Option<usize>,
    ) -> PlanId {
        add_named(
            p,
            PlanOp::Scan {
                source: ScanSourceId::Named(name.into()),
                projection: None,
                pushed_predicates: Vec::new(),
                limit,
            },
            cols,
        )
    }

    fn mk_embed(
        p: &mut PlanArena,
        input: PlanId,
        lang: &str,
        body: &str,
        out: &[(&str, LogicalType)],
    ) -> PlanId {
        add_named(
            p,
            PlanOp::Embed {
                input: Some(input),
                lang: lang.into(),
                body: body.into(),
            },
            out,
        )
    }

    fn mk_filter(p: &mut PlanArena, input: PlanId, predicate: ExprId) -> PlanId {
        let n = p.node(input).unwrap();
        let (schema, names) = (n.output_schema.clone(), n.output_names.clone());
        p.add_named_node(
            EvalDialect::Sql3vl,
            PlanOp::Filter { input, predicate },
            schema,
            names,
        )
    }

    fn mk_ab_project(p: &mut PlanArena, input: PlanId) -> PlanId {
        let e = p.exprs_mut();
        let (v, sa, sb) = (e.col(ColId(0)), e.intern_sym("a"), e.intern_sym("b"));
        let exprs = vec![e.path_get(v, &[sa]), e.path_get(v, &[sb])];
        add_named(
            p,
            PlanOp::Project { input, exprs },
            &[("a", Variant), ("b", Variant)],
        )
    }

    fn scan_proj_preds(p: &PlanArena, sc: PlanId) -> (Option<&[usize]>, &[ScanPredicate]) {
        let PlanOp::Scan {
            projection,
            pushed_predicates,
            ..
        } = &p.node(sc).unwrap().op
        else {
            panic!()
        };
        (projection.as_deref(), pushed_predicates.as_slice())
    }

    fn cmp_expr(p: &mut PlanArena, field: Option<&str>, op: BinaryOp, val: i64) -> ExprId {
        let e = p.exprs_mut();
        let base = e.col(ColId(0));
        let lhs = match field {
            Some(f) => {
                let s = e.intern_sym(f);
                e.path_get(base, &[s])
            }
            None => base,
        };
        let lit = e.lit_expr(ScalarValue::Int64(val));
        e.binary(op, lhs, lit)
    }

    #[test]
    fn pushes_predicates_and_prunes_cols_across_embeds() {
        let sp = |col, op, v| ScanPredicate {
            col,
            op: PredicateOp::Cmp(op, ScalarValue::Int64(v)),
        };
        let val_out = &[("value", Variant)][..];
        let st = |ep, es| CrossBoundaryStats {
            embed_predicates_pushed: ep,
            embed_scans_pruned: es,
        };

        // 1. Passthrough jq `.` with Filter -> Project(a, b)
        let mut p = PlanArena::new();
        let sc = mk_scan(
            &mut p,
            "t",
            &[("a", Int64), ("b", Int64), ("c", Utf8), ("d", Utf8)],
            None,
        );
        let emb = mk_embed(&mut p, sc, "jq", ".", val_out);
        let pred = cmp_expr(&mut p, Some("a"), BinaryOp::Gt, 10);
        let flt = mk_filter(&mut p, emb, pred);
        mk_ab_project(&mut p, flt);
        assert_eq!(p.optimize_cross_boundary(), st(1, 1));
        assert_eq!(
            scan_proj_preds(&p, sc),
            (Some(&[0, 1][..]), &[sp(0, CmpOp::Gt, 10)][..])
        );

        // 2. Pushes through Project above Embed
        let mut p = PlanArena::new();
        let sc = mk_scan(
            &mut p,
            "t",
            &[("a", Int64), ("b", Int64), ("c", Utf8)],
            None,
        );
        let emb = mk_embed(&mut p, sc, "jq", ".", val_out);
        let prj = mk_ab_project(&mut p, emb);
        let pred = cmp_expr(&mut p, None, BinaryOp::Eq, 5);
        mk_filter(&mut p, prj, pred);
        assert_eq!(p.optimize_cross_boundary(), st(1, 1));

        // 3. Table-driven single-filter embed cases: jq obj proj, jsonpath prune, scan limit,
        //    custom 1-col Embed::Id name, multi-col Embed::Obj.
        struct Case<'a> {
            cols: &'a [(&'a str, LogicalType)],
            lim: Option<usize>,
            lang: &'a str,
            body: &'a str,
            out: &'a [(&'a str, LogicalType)],
            field: Option<&'a str>,
            op: BinaryOp,
            val: i64,
            want: CrossBoundaryStats,
            proj: Option<&'a [usize]>,
            pred: Option<ScanPredicate>,
        }
        let cases = [
            Case {
                cols: &[
                    ("id", Int64),
                    ("age", Int64),
                    ("bio", Utf8),
                    ("blob", Binary),
                ],
                lim: None,
                lang: "jq",
                body: "{years: .age}",
                out: val_out,
                field: Some("years"),
                op: BinaryOp::Ge,
                val: 21,
                want: st(1, 1),
                proj: Some(&[0, 1]),
                pred: Some(sp(1, CmpOp::Ge, 21)),
            },
            Case {
                cols: &[("payload", Utf8), ("extra_a", Utf8), ("extra_b", Int64)],
                lim: None,
                lang: "jsonpath",
                body: "$.user.age",
                out: val_out,
                field: None,
                op: BinaryOp::Ge,
                val: 18,
                want: st(0, 1),
                proj: Some(&[0]),
                pred: None,
            },
            Case {
                cols: &[("a", Int64), ("b", Int64)],
                lim: Some(5),
                lang: "jq",
                body: ".a",
                out: val_out,
                field: None,
                op: BinaryOp::Gt,
                val: 1,
                want: st(0, 0),
                proj: None,
                pred: None,
            },
            Case {
                cols: &[("doc", Int64), ("other", Int64)],
                lim: None,
                lang: "jq",
                body: ".",
                out: &[("doc", Variant)],
                field: None,
                op: BinaryOp::Eq,
                val: 7,
                want: st(0, 0),
                proj: None,
                pred: None,
            },
            Case {
                cols: &[("user_id", Int64), ("x", Int64)],
                lim: None,
                lang: "jq",
                body: "{u: .user_id, x: .x}",
                out: &[("u", Int64), ("x", Int64)],
                field: None,
                op: BinaryOp::Eq,
                val: 5,
                want: st(1, 0),
                proj: None,
                pred: Some(sp(0, CmpOp::Eq, 5)),
            },
        ];
        for c in cases {
            let mut p = PlanArena::new();
            let sc = mk_scan(&mut p, "t", c.cols, c.lim);
            let emb = mk_embed(&mut p, sc, c.lang, c.body, c.out);
            let pred = cmp_expr(&mut p, c.field, c.op, c.val);
            mk_filter(&mut p, emb, pred);
            assert_eq!(p.optimize_cross_boundary(), c.want, "{}:{}", c.lang, c.body);
            let (proj, preds) = scan_proj_preds(&p, sc);
            assert_eq!(proj, c.proj, "{}:{}", c.lang, c.body);
            assert_eq!(preds, c.pred.as_slice(), "{}:{}", c.lang, c.body);
        }
    }

    #[test]
    fn refuses_unsound_pushdown_for_impure_nonmonotonic_and_is_null_embeds() {
        let val_out = &[("value", Variant)][..];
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
                &[("a", Int64), ("b", Int64), ("c", Utf8)],
                None,
            );
            let emb = mk_embed(&mut p, sc, lang, body, val_out);
            let pred = cmp_expr(&mut p, None, BinaryOp::Gt, 10);
            mk_filter(&mut p, emb, pred);
            assert_eq!(
                p.optimize_cross_boundary(),
                CrossBoundaryStats::default(),
                "{lang}:{body}"
            );
            assert_eq!(scan_proj_preds(&p, sc), (None, &[][..]), "{lang}:{body}");
        }

        let mut p = PlanArena::new();
        let sc = mk_scan(&mut p, "t", &[("a", Int64), ("b", Int64)], None);
        let emb = mk_embed(&mut p, sc, "jq", ".a", val_out);
        let c0 = p.exprs_mut().col(ColId(0));
        let pred = p.exprs_mut().unary(UnaryOp::IsNull, c0);
        mk_filter(&mut p, emb, pred);
        assert_eq!(p.optimize_cross_boundary().embed_predicates_pushed, 0);
    }
}
