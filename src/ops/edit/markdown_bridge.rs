//! Lossless Markdown + embedded frontmatter editing bridge for [`super::EditSession`].

use alloc::boxed::Box;
use alloc::vec::Vec;

use crate::formats::markdown::cst::{
    FrontmatterInfo, MdTarget, apply_md_delete, apply_md_delete_fact, apply_md_insert,
    apply_md_set, apply_md_set_fact, frontmatter_body_bytes, frontmatter_format, frontmatter_info,
    insert_new_frontmatter, markdown_driver, md_target_node, resolve_md_path, set_frontmatter_body,
    set_frontmatter_lang,
};
use crate::model::cst::SyntaxKind as SK;
use crate::model::cst::driver::{
    EditStep, FactEdit, FactSelector, InsertSpec, Position, ValueSpec, parse_canonical_index,
};
use crate::model::cst::layout::EditError;
use crate::model::cst::tree::{ChildId, CstTree, NodeId};
use crate::model::cst::trivia::CommentPolicy;
use crate::model::format::FormatId;

use super::{EditOptions, EditSession, EditTarget, InnerFmState};

#[inline]
fn fm_subpath<'a>(steps: &'a [EditStep<'a>]) -> Option<&'a [EditStep<'a>]> {
    if steps.first() == Some(&EditStep::Key("frontmatter")) {
        let rest = &steps[1..];
        if !rest.is_empty()
            && !matches!(
                rest[0],
                EditStep::Key("#text" | "@lang") | EditStep::Attr("lang")
            )
        {
            return Some(rest);
        }
    }
    None
}

fn is_yaml_blank_or_comment_only(body: &[u8]) -> bool {
    let Ok(s) = core::str::from_utf8(body) else {
        return false;
    };
    s.lines().all(|l| {
        let t = l.trim_start_matches([' ', '\t']);
        t.is_empty() || t.starts_with('#')
    })
}

/// Opens or reuses the lazily cached inner frontmatter [`EditSession`] for `session`.
/// Returns `Ok(None)` when no inner CST driver is enabled for the frontmatter language.
fn run_inner_fm<R>(
    session: &mut EditSession,
    allow_empty_seed: bool,
    mutates: bool,
    op: impl FnOnce(&mut EditSession) -> Result<R, EditError>,
) -> Result<Option<(FrontmatterInfo, R)>, EditError> {
    let info = frontmatter_info(&session.tree).ok_or(EditError::NotFound)?;
    let Some(inner_fmt) = frontmatter_format(info.lang) else {
        return Ok(None);
    };
    let policy = session.comment_policy;
    let edit_anchors = session.edit_anchors;

    let reuse = session.inner_fm.as_ref().is_some_and(|st| st.info == info);
    let mut seeded_yaml = false;
    if !reuse {
        let body = frontmatter_body_bytes(&session.tree, info);
        let is_blank = body.iter().all(|b| b.is_ascii_whitespace());
        let is_comment_only_yaml =
            inner_fmt == FormatId::Yaml && is_yaml_blank_or_comment_only(&body);
        let mut preserved_prefix = Vec::new();
        let inner = if (is_blank || is_comment_only_yaml) && allow_empty_seed {
            match inner_fmt {
                FormatId::Yaml => {
                    seeded_yaml = true;
                    if !is_blank {
                        preserved_prefix = body;
                        if !preserved_prefix.ends_with(b"\n") && !preserved_prefix.ends_with(b"\r")
                        {
                            preserved_prefix.extend_from_slice(info.eol);
                        }
                    }
                    let mut seeded = Vec::with_capacity(23 + info.eol.len());
                    seeded.extend_from_slice(b"__stury_fm_seed__: null");
                    seeded.extend_from_slice(info.eol);
                    EditSession::parse(&seeded, inner_fmt)?
                }
                FormatId::Json => {
                    let mut seeded = Vec::with_capacity(2 + info.eol.len());
                    seeded.extend_from_slice(b"{}");
                    seeded.extend_from_slice(info.eol);
                    EditSession::parse(&seeded, inner_fmt)?
                }
                _ => EditSession::parse(&body, inner_fmt)?,
            }
        } else {
            if (is_blank || is_comment_only_yaml) && inner_fmt != FormatId::Toml {
                return Err(EditError::NotFound);
            }
            EditSession::parse(&body, inner_fmt)?
        };
        session.inner_fm = Some(InnerFmState {
            session: Box::new(inner),
            info,
            preserved_prefix,
            dirty: false,
        });
    }

    let st = session.inner_fm.as_mut().unwrap();
    st.session.set_comment_policy(policy);
    st.session.set_edit_anchors(edit_anchors);
    let res = op(&mut st.session);
    match res {
        Ok(val) => {
            if seeded_yaml {
                st.session.delete_with_policy(
                    EditTarget::Path(&[EditStep::Key("__stury_fm_seed__")]),
                    CommentPolicy::PreserveDetached,
                )?;
            }
            if mutates {
                st.dirty = true;
            }
            Ok(Some((info, val)))
        }
        Err(e) => {
            if seeded_yaml {
                session.inner_fm = None;
            }
            Err(e)
        }
    }
}

/// Flushes any dirty cached `inner_fm` session back into `session.tree` once.
pub(super) fn md_flush_inner_fm(
    session: &mut EditSession,
    policy: CommentPolicy,
    edit_anchors: bool,
) -> Result<(), EditError> {
    let Some(mut st) = session.inner_fm.take() else {
        return Ok(());
    };
    if !st.dirty {
        return Ok(());
    }
    let committed = st.session.commit(EditOptions {
        comment_policy: policy,
        edit_anchors,
        ..Default::default()
    })?;
    session.pending_unshared.extend(committed.unshared);
    let mut final_body = st.preserved_prefix;
    final_body.extend_from_slice(&committed.bytes);
    set_frontmatter_body(&mut session.tree, st.info, final_body)
}

fn dispatch_md_path<T>(
    session: &mut EditSession,
    steps: &[EditStep<'_>],
    arg: T,
    flush_outer_fm: bool,
    fm_op: impl FnOnce(&mut EditSession, &[EditStep<'_>], T) -> Result<(), EditError>,
    cst_op: impl FnOnce(&mut CstTree, MdTarget, T) -> Result<(), EditError>,
) -> Result<(), EditError> {
    if let Some(rest) = fm_subpath(steps) {
        let info = frontmatter_info(&session.tree).ok_or(EditError::NotFound)?;
        if frontmatter_format(info.lang).is_some() {
            let _ = run_inner_fm(session, false, true, |s| fm_op(s, rest, arg))?;
            return Ok(());
        }
        return Err(EditError::InvalidTarget);
    }
    if steps.first() == Some(&EditStep::Key("frontmatter")) {
        let is_lang = flush_outer_fm
            || matches!(
                steps.get(1),
                Some(EditStep::Key("@lang") | EditStep::Attr("lang"))
            );
        if is_lang {
            md_flush_inner_fm(session, session.comment_policy, session.edit_anchors)?;
        } else {
            session.inner_fm = None;
        }
    }
    let target = resolve_md_path(&session.tree, steps)?;
    cst_op(&mut session.tree, target, arg)
}

pub(super) fn md_resolve_path(
    session: &mut EditSession,
    steps: &[EditStep<'_>],
) -> Result<ChildId, EditError> {
    if let Some(rest) = fm_subpath(steps) {
        if let Some((info, _)) =
            run_inner_fm(session, false, false, |s| s.resolve(EditTarget::Path(rest)))?
        {
            return Ok(ChildId::node(info.fm_node)?);
        }
        return Err(EditError::InvalidTarget);
    }
    let target = resolve_md_path(&session.tree, steps)?;
    let nid = md_target_node(&session.tree, target)?;
    Ok(ChildId::node(nid)?)
}

pub(super) fn md_set_path(
    session: &mut EditSession,
    steps: &[EditStep<'_>],
    value: ValueSpec,
) -> Result<(), EditError> {
    // Route structured `ValueSpec::Object` updates on `.frontmatter` through `inner_fm`
    // so YAML 1.1 quoting / TOML / JSON formatting are never bypassed.
    if steps == [EditStep::Key("frontmatter")]
        && let ValueSpec::Object(members) = value
    {
        let info = frontmatter_info(&session.tree).ok_or(EditError::NotFound)?;
        if frontmatter_format(info.lang).is_some() {
            return session.transaction(|session| {
                let mut rest_members = Vec::new();
                for (k, v) in members {
                    if k == "#text" {
                        session.inner_fm = None;
                        let target = resolve_md_path(
                            &session.tree,
                            &[EditStep::Key("frontmatter"), EditStep::Key("#text")],
                        )?;
                        apply_md_set(&mut session.tree, target, v)?;
                    } else if k == "@lang" {
                        md_flush_inner_fm(session, session.comment_policy, session.edit_anchors)?;
                        let ValueSpec::String(s) = v else {
                            return Err(EditError::UnspellableValue);
                        };
                        set_frontmatter_lang(&mut session.tree, info.fm_node, &s)?;
                    } else if !k.starts_with('@') {
                        rest_members.push((k, v));
                    }
                }
                if !rest_members.is_empty() {
                    run_inner_fm(session, true, true, |s| {
                        for (k, v) in rest_members {
                            s.set_path(&[EditStep::Key(&k)], v, false)?;
                        }
                        Ok(())
                    })?;
                }
                Ok(())
            });
        }
        let target = resolve_md_path(&session.tree, steps)?;
        return apply_md_set(&mut session.tree, target, ValueSpec::Object(members));
    }

    dispatch_md_path(
        session,
        steps,
        value,
        false,
        |s, rest, v| s.set(EditTarget::Path(rest), v),
        apply_md_set,
    )
}

pub(super) fn md_insert_path(
    session: &mut EditSession,
    steps: &[EditStep<'_>],
    pos: Position,
    spec: InsertSpec,
) -> Result<NodeId, EditError> {
    // Creating a brand-new YAML frontmatter block from `ValueSpec::Object` uses document EOL
    // and routes keys through YAML CST (when `fmt-yaml` is enabled) so YAML 1.1 quoting applies.
    if steps.is_empty()
        && matches!(
            &spec,
            InsertSpec::Member {
                key,
                value: ValueSpec::Object(_),
            } if key == "frontmatter"
        )
        && frontmatter_format("yaml").is_some()
    {
        let InsertSpec::Member {
            value: ValueSpec::Object(members),
            ..
        } = spec
        else {
            unreachable!()
        };
        let mut fm_nid = NodeId::NONE;
        session.transaction(|session| {
            fm_nid = insert_new_frontmatter(&mut session.tree, "yaml", Vec::new())?;
            if !members.is_empty() {
                run_inner_fm(session, true, true, |s| {
                    for (mk, mv) in members {
                        let _ = s.insert(
                            EditTarget::Path(&[]),
                            Position::Last,
                            InsertSpec::Member { key: mk, value: mv },
                        )?;
                    }
                    Ok(())
                })?;
            }
            Ok::<(), EditError>(())
        })?;
        return Ok(fm_nid);
    }

    if steps.first() == Some(&EditStep::Key("frontmatter")) {
        let rest = &steps[1..];
        if rest.is_empty()
            || !matches!(
                rest[0],
                EditStep::Key("#text" | "@lang") | EditStep::Attr("lang")
            )
        {
            let info = frontmatter_info(&session.tree).ok_or(EditError::NotFound)?;
            if frontmatter_format(info.lang).is_some() {
                let _ = run_inner_fm(session, rest.is_empty(), true, |s| {
                    let is_seq = s
                        .resolve(EditTarget::Path(rest))
                        .ok()
                        .and_then(|c| c.as_node())
                        .and_then(|n| s.tree().kind_of(n))
                        .is_some_and(|k| matches!(k, SK::ARRAY | SK::SEQUENCE));
                    if is_seq && let InsertSpec::Member { key, value } = spec {
                        let seq_pos = if key == "-" {
                            Position::Last
                        } else if let Some(idx) = parse_canonical_index(&key) {
                            Position::At(idx)
                        } else {
                            return Err(EditError::InvalidTarget);
                        };
                        let _ =
                            s.insert(EditTarget::Path(rest), seq_pos, InsertSpec::Item(value))?;
                        return Ok(());
                    }
                    let _ = s.insert(EditTarget::Path(rest), pos, spec)?;
                    Ok(())
                })?;
                return Ok(info.fm_node);
            }
            return Err(EditError::InvalidTarget);
        }
    }
    let target = resolve_md_path(&session.tree, steps)?;
    apply_md_insert(&mut session.tree, target, pos, spec)
}

pub(super) fn md_delete_path(
    session: &mut EditSession,
    steps: &[EditStep<'_>],
    policy: CommentPolicy,
) -> Result<(), EditError> {
    dispatch_md_path(
        session,
        steps,
        policy,
        false,
        |s, rest, pol| s.delete_with_policy(EditTarget::Path(rest), pol),
        |tree, target, _| apply_md_delete(tree, target),
    )
}

pub(super) fn md_rename_path(
    session: &mut EditSession,
    steps: &[EditStep<'_>],
    new_key: &str,
) -> Result<(), EditError> {
    dispatch_md_path(
        session,
        steps,
        new_key,
        false,
        |s, rest, nk| s.rename(EditTarget::Path(rest), nk),
        |tree, target, nk| {
            let nid = md_target_node(tree, target)?;
            markdown_driver().rename(tree, ChildId::node(nid)?, nk)
        },
    )
}

pub(super) fn md_replace_raw_path(
    session: &mut EditSession,
    steps: &[EditStep<'_>],
    raw: &str,
) -> Result<(), EditError> {
    dispatch_md_path(
        session,
        steps,
        raw,
        false,
        |s, rest, r| s.replace_raw(EditTarget::Path(rest), r),
        |tree, target, r| {
            let nid = md_target_node(tree, target)?;
            markdown_driver().replace_raw(tree, ChildId::node(nid)?, r)
        },
    )
}

pub(super) fn md_set_fact_path(
    session: &mut EditSession,
    steps: &[EditStep<'_>],
    fact: FactEdit,
) -> Result<(), EditError> {
    dispatch_md_path(
        session,
        steps,
        fact,
        true,
        |s, rest, f| s.set_fact(EditTarget::Path(rest), f),
        apply_md_set_fact,
    )
}

pub(super) fn md_delete_fact_path(
    session: &mut EditSession,
    steps: &[EditStep<'_>],
    selector: FactSelector,
) -> Result<(), EditError> {
    dispatch_md_path(
        session,
        steps,
        selector,
        true,
        |s, rest, sel| s.delete_fact(EditTarget::Path(rest), sel),
        apply_md_delete_fact,
    )
}
