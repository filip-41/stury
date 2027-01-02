//! Shared CST editing, verification, and assertion DSL for integration tests.

#![allow(dead_code)]

use stury::model::cst::{
    CommentPolicy, CstBuilder, CstTree, FormatId, NodeId, SourceBuf, SpanRef, SyntaxKind, TokenKind,
};
use stury::ops::edit::{
    CommitResult, EditOptions, EditSession, EditStep, EditTarget, FactEdit, FactSelector,
    InsertSpec, Position, ValueSpec,
};

pub fn verify_opts() -> EditOptions {
    EditOptions {
        verify: true,
        ..Default::default()
    }
}

fn opts_target(fmt: FormatId) -> EditOptions {
    EditOptions {
        target_format: Some(fmt),
        verify: true,
        ..Default::default()
    }
}

fn opts_delete_attached() -> EditOptions {
    EditOptions {
        comment_policy: CommentPolicy::DeleteAttached,
        verify: true,
        ..Default::default()
    }
}

fn opts_unshare() -> EditOptions {
    EditOptions {
        verify: true,
        edit_anchors: true,
        ..Default::default()
    }
}

pub fn src_buf(src: impl AsRef<[u8]>) -> SourceBuf {
    SourceBuf::from_utf8(src.as_ref().to_vec()).expect("utf8 source")
}

pub fn render_str(tree: &CstTree) -> String {
    String::from_utf8(tree.render()).expect("utf8 render")
}

#[cfg(feature = "fmt-json")]
pub fn tape_to_json(tape: &stury::model::TreeTape<'_>) -> String {
    use stury::model::write::FormatWriter;

    let mut out = Vec::new();
    let mut w = stury::formats::json::write::JsonWriter::new(
        FormatId::Json,
        crate::common::compact_write_opts(),
    )
    .expect("json writer");
    w.write_tree(tape, None, &mut out).expect("write json");
    w.finish(&mut out).expect("finish json");
    String::from_utf8(out).expect("utf8").trim_end().to_owned()
}

#[inline]
pub const fn k(name: &str) -> EditStep<'_> {
    EditStep::Key(name)
}

#[inline]
pub const fn idx(i: usize) -> EditStep<'static> {
    EditStep::Index(i)
}

#[inline]
pub const fn p<'a>(steps: &'a [EditStep<'a>]) -> EditTarget<'a> {
    EditTarget::Path(steps)
}

#[inline]
pub fn vstr(s: &str) -> ValueSpec {
    ValueSpec::String(s.into())
}

#[inline]
pub fn vraw(s: &str) -> ValueSpec {
    ValueSpec::Raw(s.into())
}

#[inline]
pub fn member(key: &str, value: ValueSpec) -> InsertSpec {
    InsertSpec::Member {
        key: key.into(),
        value,
    }
}

#[inline]
pub fn item(value: ValueSpec) -> InsertSpec {
    InsertSpec::Item(value)
}

pub fn open(src: impl AsRef<[u8]>, fmt: FormatId) -> EditSession {
    EditSession::parse(src.as_ref(), fmt).expect("EditSession::parse")
}

pub fn edit_commit(
    src: impl AsRef<[u8]>,
    fmt: FormatId,
    f: impl FnOnce(&mut EditSession),
) -> CommitResult {
    let mut s = open(src, fmt);
    f(&mut s);
    s.commit_ok()
}

fn edit_bytes(src: impl AsRef<[u8]>, fmt: FormatId, f: impl FnOnce(&mut EditSession)) -> Vec<u8> {
    edit_commit(src, fmt, f).bytes
}

pub fn edit_str(src: impl AsRef<[u8]>, fmt: FormatId, f: impl FnOnce(&mut EditSession)) -> String {
    String::from_utf8(edit_bytes(src, fmt, f)).expect("utf8 commit")
}

pub fn assert_noop_roundtrip(raw: &[u8], fmt: FormatId) {
    let mut session = EditSession::parse(raw, fmt).expect("parse");
    assert!(session.tree().is_clean());
    let res = session.commit(verify_opts()).expect("noop commit");
    assert_eq!(res.bytes, raw);
    assert!(res.edits.is_empty());
    assert!(res.dropped.is_empty());
}

#[allow(unused_imports)]
pub use crate::common::assert_contains_all;

#[track_caller]
pub fn assert_not_contains_any(got: &str, needles: &[&str]) {
    for &n in needles {
        assert!(!got.contains(n), "unexpected {n:?} in:\n{got}");
    }
}

pub fn make_xml_doctype_tree(dt: &[u8], root_tag: &[u8], with_eof: bool) -> CstTree {
    let mut raw = dt.to_vec();
    let dt_len = raw.len();
    raw.push(b'<');
    raw.extend_from_slice(root_tag);
    raw.extend_from_slice(b"/>");
    let mut b = CstBuilder::new(FormatId::Xml, SourceBuf::from_utf8(raw).expect("utf8"));
    b.start_node(SyntaxKind::XML_DOCUMENT, 0, 0).unwrap();
    b.start_node(SyntaxKind::XML_DOCTYPE, 0, 0).unwrap();
    b.push_token(
        TokenKind::DIRECTIVE,
        0,
        SpanRef::source(0, dt_len).unwrap(),
        &[],
        &[],
    )
    .unwrap();
    b.finish_node().unwrap();
    b.start_node(SyntaxKind::XML_ELEMENT, 0, 0).unwrap();
    b.start_node(SyntaxKind::XML_EMPTY_TAG, 0, 0).unwrap();
    b.push_token(
        TokenKind::PUNCT,
        0,
        SpanRef::source(dt_len, 1).unwrap(),
        &[],
        &[],
    )
    .unwrap();
    b.push_token(
        TokenKind::IDENT,
        0,
        SpanRef::source(dt_len + 1, root_tag.len()).unwrap(),
        &[],
        &[],
    )
    .unwrap();
    b.push_token(
        TokenKind::PUNCT,
        0,
        SpanRef::source(dt_len + 1 + root_tag.len(), 2).unwrap(),
        &[],
        &[],
    )
    .unwrap();
    b.finish_node().unwrap();
    b.finish_node().unwrap();
    if with_eof {
        b.push_token(
            TokenKind::EOF,
            0,
            SpanRef::source(dt_len + 3 + root_tag.len(), 0).unwrap(),
            &[],
            &[],
        )
        .unwrap();
    }
    b.finish_node().unwrap();
    b.finish().unwrap()
}

pub trait SessionExt {
    fn set_k(&mut self, key: &str, val: ValueSpec);
    fn set_p(&mut self, path: &[EditStep<'_>], val: ValueSpec);
    fn del_k(&mut self, key: &str);
    fn del_p(&mut self, path: &[EditStep<'_>]);
    fn ins_m(
        &mut self,
        path: &[EditStep<'_>],
        pos: Position,
        key: &str,
        value: ValueSpec,
    ) -> NodeId;
    fn ins_i(&mut self, path: &[EditStep<'_>], pos: Position, value: ValueSpec) -> NodeId;
    fn ins_raw(&mut self, path: &[EditStep<'_>], pos: Position, raw: &str) -> NodeId;
    fn ren_p(&mut self, path: &[EditStep<'_>], new_key: &str);
    fn rep_raw(&mut self, path: &[EditStep<'_>], raw: &str);
    fn mv(&mut self, src: &[EditStep<'_>], dst: &[EditStep<'_>], pos: Position);
    fn reord(&mut self, path: &[EditStep<'_>], order: &[usize]);
    fn fact_set(&mut self, path: &[EditStep<'_>], fact: FactEdit);
    fn fact_del(&mut self, path: &[EditStep<'_>], sel: FactSelector);
    fn render_str(&self) -> String;
    fn commit_ok(&mut self) -> CommitResult;
    fn commit_str(&mut self) -> String;
    fn commit_with(&mut self, opts: EditOptions) -> CommitResult;
    fn commit_target(&mut self, fmt: FormatId) -> CommitResult;
    fn commit_del_attached(&mut self) -> String;
    fn commit_unshare(&mut self) -> CommitResult;
    fn commit_unshare_str(&mut self) -> String;
}

impl SessionExt for EditSession {
    fn set_k(&mut self, key: &str, val: ValueSpec) {
        self.set(EditTarget::Path(&[EditStep::Key(key)]), val)
            .unwrap();
    }

    fn set_p(&mut self, path: &[EditStep<'_>], val: ValueSpec) {
        self.set(EditTarget::Path(path), val).unwrap();
    }

    fn del_k(&mut self, key: &str) {
        self.delete(EditTarget::Path(&[EditStep::Key(key)]))
            .unwrap();
    }

    fn del_p(&mut self, path: &[EditStep<'_>]) {
        self.delete(EditTarget::Path(path)).unwrap();
    }

    fn ins_m(
        &mut self,
        path: &[EditStep<'_>],
        pos: Position,
        key: &str,
        value: ValueSpec,
    ) -> NodeId {
        self.insert(EditTarget::Path(path), pos, member(key, value))
            .unwrap()
    }

    fn ins_i(&mut self, path: &[EditStep<'_>], pos: Position, value: ValueSpec) -> NodeId {
        self.insert(EditTarget::Path(path), pos, item(value))
            .unwrap()
    }

    fn ins_raw(&mut self, path: &[EditStep<'_>], pos: Position, raw: &str) -> NodeId {
        self.insert(EditTarget::Path(path), pos, InsertSpec::Raw(raw.into()))
            .unwrap()
    }

    fn ren_p(&mut self, path: &[EditStep<'_>], new_key: &str) {
        self.rename(EditTarget::Path(path), new_key).unwrap();
    }

    fn rep_raw(&mut self, path: &[EditStep<'_>], raw: &str) {
        self.replace_raw(EditTarget::Path(path), raw).unwrap();
    }

    fn mv(&mut self, src: &[EditStep<'_>], dst: &[EditStep<'_>], pos: Position) {
        self.move_node(EditTarget::Path(src), EditTarget::Path(dst), pos)
            .unwrap();
    }

    fn reord(&mut self, path: &[EditStep<'_>], order: &[usize]) {
        self.reorder(EditTarget::Path(path), order).unwrap();
    }

    fn fact_set(&mut self, path: &[EditStep<'_>], fact: FactEdit) {
        self.set_fact(EditTarget::Path(path), fact).unwrap();
    }

    fn fact_del(&mut self, path: &[EditStep<'_>], sel: FactSelector) {
        self.delete_fact(EditTarget::Path(path), sel).unwrap();
    }

    fn render_str(&self) -> String {
        String::from_utf8(self.tree().render()).expect("utf8 render")
    }

    fn commit_ok(&mut self) -> CommitResult {
        self.commit(verify_opts()).expect("verified commit")
    }

    fn commit_str(&mut self) -> String {
        String::from_utf8(self.commit_ok().bytes).expect("utf8 commit")
    }

    fn commit_with(&mut self, opts: EditOptions) -> CommitResult {
        self.commit(opts).expect("commit")
    }

    fn commit_target(&mut self, fmt: FormatId) -> CommitResult {
        self.commit_with(opts_target(fmt))
    }

    fn commit_del_attached(&mut self) -> String {
        String::from_utf8(self.commit_with(opts_delete_attached()).bytes).expect("utf8 commit")
    }

    fn commit_unshare(&mut self) -> CommitResult {
        self.commit_with(opts_unshare())
    }

    fn commit_unshare_str(&mut self) -> String {
        String::from_utf8(self.commit_unshare().bytes).expect("utf8 commit")
    }
}
