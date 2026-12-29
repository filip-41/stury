//! Static CSS Selectors Level 4 compiler (combinators, namespaces, all 7 attribute operators +
//! `i`/`s` flags, structural & logical pseudo-classes `:is`/`:where`/`:not`/`:has`/`:nth-child(An+B
//! of S)`, form/content pseudo-classes, and `pup` display suffixes) lowering onto
//! [`crate::ir::nav::NavPlan`].

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::string::String;
use alloc::vec;
use alloc::vec::Vec;

use crate::ir::EmbedSpec;
use crate::ir::nav::{
    AttrCase, AttrOp, CssPseudo, DisplaySuffix, HasScope, NameTest, NavAxis, NavDialect, NavOp,
    NavPlan, NavPred, NodeTest,
};
use crate::lang::{
    CompileError, CompileErrorKind, DEFAULT_MAX_QUERY_DEPTH, hex_nib, looks_like_embed_start,
    scan_trailing_embeds,
};

const HTML_NS_URI: &str = "http://www.w3.org/1999/xhtml";

#[inline]
const fn is_css_ws(b: u8) -> bool {
    matches!(b, b' ' | b'\t' | b'\r' | b'\n' | 0x0C)
}

#[inline]
const fn syn(offset: usize, msg: &'static str) -> CompileError {
    CompileError::new(offset, CompileErrorKind::Syntax, msg)
}

/// Compilation options for CSS Selectors Level 4 queries.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CssOptions {
    /// Static `(prefix, namespace_uri)` bindings (`@namespace` equivalents).
    pub namespaces: Vec<(String, String)>,
    /// Optional default namespace URI for unprefixed type selectors.
    pub default_namespace: Option<String>,
    /// HTML ASCII case-insensitive element/attribute matching (defaults to `true`).
    pub html_mode: bool,
    /// Quirks mode (ASCII case-insensitive `.class` and `#id` matching).
    pub quirks_mode: bool,
    /// Maximum selector nesting depth (`:is`/`:not`/`:has`).
    pub max_depth: usize,
}

impl Default for CssOptions {
    #[inline]
    fn default() -> Self {
        Self {
            namespaces: Vec::new(),
            default_namespace: None,
            html_mode: true,
            quirks_mode: false,
            max_depth: DEFAULT_MAX_QUERY_DEPTH,
        }
    }
}

/// Compiles a CSS Selectors Level 4 string (with optional `pup` display suffix) using default options.
pub fn compile(src: &str) -> Result<NavPlan, CompileError> {
    compile_with_options(src, &CssOptions::default())
}

fn css_plan(ops: Vec<NavOp>, opts: &CssOptions) -> NavPlan {
    let mut plan = NavPlan::with_ops(NavDialect::Css, ops);
    plan.html_mode = opts.html_mode;
    plan.quirks_mode = opts.quirks_mode;
    plan
}

fn split_css_trailing_embeds(
    src: &str,
    max_depth: usize,
) -> Result<(&str, Vec<EmbedSpec>), CompileError> {
    let bytes = src.as_bytes();
    if !bytes.contains(&b'~') {
        return Ok((src, Vec::new()));
    }
    let (mut i, mut bracket, mut paren, mut quote) = (0usize, 0usize, 0usize, 0u8);
    while i < bytes.len() {
        let b = bytes[i];
        if quote != 0 {
            if b == b'\\' && i + 1 < bytes.len() {
                i += 2;
                continue;
            }
            if b == quote {
                quote = 0;
            }
            i += 1;
            continue;
        }
        match b {
            b'\\' => {
                i += 2;
                continue;
            }
            b'/' if bytes.get(i + 1) == Some(&b'*') => {
                i += 2;
                while i + 1 < bytes.len() && !(bytes[i] == b'*' && bytes[i + 1] == b'/') {
                    i += 1;
                }
                i = (i + 2).min(bytes.len());
                continue;
            }
            b':' if bytes
                .get(i + 1..i + 9)
                .is_some_and(|s| s.eq_ignore_ascii_case(b"matches(")) =>
            {
                let mut j = i + 9;
                while j < bytes.len() {
                    if is_css_ws(bytes[j]) {
                        j += 1;
                    } else if bytes[j] == b'/' && bytes.get(j + 1) == Some(&b'*') {
                        j += 2;
                        while j + 1 < bytes.len() && !(bytes[j] == b'*' && bytes[j + 1] == b'/') {
                            j += 1;
                        }
                        j = (j + 2).min(bytes.len());
                    } else {
                        break;
                    }
                }
                if bytes.get(j) == Some(&b'/') {
                    j += 1;
                    while j < bytes.len() {
                        if bytes[j] == b'\\' && j + 1 < bytes.len() {
                            j += 2;
                            continue;
                        }
                        if bytes[j] == b'/' {
                            j += 1;
                            break;
                        }
                        j += 1;
                    }
                }
                paren += 1;
                i = j;
                continue;
            }
            b'"' | b'\'' => quote = b,
            b'[' => bracket += 1,
            b']' => bracket = bracket.saturating_sub(1),
            b'(' => paren += 1,
            b')' => paren = paren.saturating_sub(1),
            b'~' if bracket == 0 && paren == 0 && looks_like_embed_start(bytes, i) => {
                let embeds = scan_trailing_embeds(src, i, max_depth)?;
                return Ok((src[..i].trim_end(), embeds));
            }
            _ => {}
        }
        i += 1;
    }
    Ok((src, Vec::new()))
}

/// Compiles a CSS Selectors Level 4 string with explicit [`CssOptions`] into a [`NavPlan`].
pub fn compile_with_options(src: &str, opts: &CssOptions) -> Result<NavPlan, CompileError> {
    let (sel_part, post_embeds) = split_css_trailing_embeds(src, opts.max_depth)?;
    if sel_part.trim().is_empty() && !post_embeds.is_empty() {
        let mut plan = css_plan(vec![NavOp::Root], opts);
        plan.set_post_embeds(post_embeds);
        return Ok(plan);
    }
    let (body, suffix) = split_display_suffix(sel_part)?;
    let mut p = Parser {
        src: body,
        bytes: body.as_bytes(),
        pos: 0,
        opts,
        depth: 0,
    };
    p.skip_ws();
    if p.pos >= p.bytes.len() {
        return Err(p.syn("empty CSS selector"));
    }
    let list = p.parse_selector_list(false)?;
    p.skip_ws();
    if p.pos != p.bytes.len() {
        return Err(p.syn("unexpected trailing token in CSS selector"));
    }
    let mut plan = if list.len() == 1 {
        compile_complex(&list[0], opts, true)
    } else {
        css_plan(
            vec![NavOp::Union(
                list.iter()
                    .map(|c| compile_complex(c, opts, true))
                    .collect(),
            )],
            opts,
        )
    };
    plan.display_suffix = suffix;
    plan.set_post_embeds(post_embeds);
    Ok(plan)
}

fn split_display_suffix(src: &str) -> Result<(&str, DisplaySuffix), CompileError> {
    let trimmed = src.trim_end();
    let Some(open) = trimmed.ends_with('}').then(|| trimmed.rfind('{')).flatten() else {
        return Ok((trimmed, DisplaySuffix::Default));
    };
    let (inner, before) = (
        trimmed[open + 1..trimmed.len() - 1].trim(),
        &trimmed[..open],
    );
    let kw_start = before
        .char_indices()
        .rfind(|&(_, c)| !c.is_ascii_alphanumeric() && c != '-' && c != '_')
        .map_or(0, |(i, c)| i + c.len_utf8());
    let prefix = before[..kw_start].trim_end();
    if kw_start > 0 && before[..kw_start].len() == prefix.len() {
        return Ok((trimmed, DisplaySuffix::Default));
    }
    let suffix = match &before[kw_start..] {
        "json" if inner.is_empty() => DisplaySuffix::Json,
        "text" if inner.is_empty() => DisplaySuffix::Text,
        "html" if inner.is_empty() => DisplaySuffix::Html,
        "table" if inner.is_empty() => DisplaySuffix::Table,
        "attr" if !inner.is_empty() => DisplaySuffix::Attr(String::from(inner)),
        "json" | "text" | "html" | "table" | "attr" => {
            return Err(syn(open, "invalid display suffix"));
        }
        _ => return Ok((trimmed, DisplaySuffix::Default)),
    };
    Ok((prefix, suffix))
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Comb {
    Desc,
    Child,
    Next,
    Subseq,
}

#[derive(Debug, Clone)]
struct Compound {
    elem: NodeTest,
    preds: Vec<NavPred>,
}

#[derive(Debug, Clone)]
struct Complex {
    leading: Option<Comb>,
    first: Compound,
    rest: Vec<(Comb, Compound)>,
}

fn push_preds(ops: &mut Vec<NavOp>, preds: &[NavPred]) {
    for p in preds {
        ops.push(if let NavPred::RelativeHas { scope, sub } = p {
            NavOp::RelativeHas {
                scope: *scope,
                sub: sub.clone(),
            }
        } else {
            NavOp::Filter(p.clone())
        });
    }
}

fn compile_complex(c: &Complex, opts: &CssOptions, rooted: bool) -> NavPlan {
    let mut ops = if rooted {
        vec![
            NavOp::Root,
            NavOp::Step {
                axis: NavAxis::Descendant,
                test: c.first.elem.clone(),
            },
        ]
    } else {
        vec![NavOp::Step {
            axis: NavAxis::SelfNode,
            test: c.first.elem.clone(),
        }]
    };
    push_preds(&mut ops, &c.first.preds);
    for (comb, comp) in &c.rest {
        ops.push(match comb {
            Comb::Next => NavOp::NextElemSibling(comp.elem.clone()),
            _ => NavOp::Step {
                axis: match comb {
                    Comb::Desc => NavAxis::Descendant,
                    Comb::Child => NavAxis::Child,
                    Comb::Subseq => NavAxis::FollowingSibling,
                    Comb::Next => unreachable!(),
                },
                test: comp.elem.clone(),
            },
        });
        push_preds(&mut ops, &comp.preds);
    }
    css_plan(ops, opts)
}

fn fold_balanced<F>(mut items: Vec<NavPred>, combine: F, empty: NavPred) -> NavPred
where
    F: Fn(Box<NavPred>, Box<NavPred>) -> NavPred,
{
    if items.is_empty() {
        return empty;
    }
    while items.len() > 1 {
        let mut next = Vec::with_capacity(items.len().div_ceil(2));
        let mut it = items.into_iter();
        while let Some(a) = it.next() {
            if let Some(b) = it.next() {
                next.push(combine(Box::new(a), Box::new(b)));
            } else {
                next.push(a);
            }
        }
        items = next;
    }
    items.pop().unwrap()
}

fn compound_to_pred(c: &Compound) -> NavPred {
    if c.preds.is_empty() {
        return NavPred::NodeTest(c.elem.clone());
    }
    let mut items = Vec::with_capacity(c.preds.len() + 1);
    items.push(NavPred::NodeTest(c.elem.clone()));
    items.extend(c.preds.iter().cloned());
    fold_balanced(items, NavPred::And, NavPred::Bool(true))
}

fn complex_to_pred(c: &Complex, opts: &CssOptions) -> NavPred {
    let Some((_, last)) = c.rest.last() else {
        return compound_to_pred(&c.first);
    };
    let mut rev_ops = Vec::new();
    for i in (0..c.rest.len()).rev() {
        let cb = c.rest[i].0;
        let cp = if i == 0 { &c.first } else { &c.rest[i - 1].1 };
        if cb == Comb::Next {
            rev_ops.push(NavOp::StepFiltered {
                axis: NavAxis::PrecedingSibling,
                test: NodeTest::Any,
                preds: vec![NavPred::Int(1)],
            });
            rev_ops.push(NavOp::Filter(NavPred::NodeTest(cp.elem.clone())));
        } else {
            rev_ops.push(NavOp::Step {
                axis: match cb {
                    Comb::Child => NavAxis::Parent,
                    Comb::Desc => NavAxis::Ancestor,
                    _ => NavAxis::PrecedingSibling,
                },
                test: cp.elem.clone(),
            });
        }
        push_preds(&mut rev_ops, &cp.preds);
    }
    NavPred::And(
        Box::new(compound_to_pred(last)),
        Box::new(NavPred::Query {
            plan: css_plan(rev_ops, opts),
            singular: false,
        }),
    )
}

fn list_to_pred(list: &[Complex], opts: &CssOptions) -> NavPred {
    let items = list.iter().map(|c| complex_to_pred(c, opts)).collect();
    fold_balanced(items, NavPred::Or, NavPred::Bool(false))
}

struct Parser<'a> {
    src: &'a str,
    bytes: &'a [u8],
    pos: usize,
    opts: &'a CssOptions,
    depth: usize,
}

impl<'a> Parser<'a> {
    #[inline]
    fn peek(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }
    #[inline]
    fn syn(&self, m: &'static str) -> CompileError {
        syn(self.pos, m)
    }
    #[inline]
    fn expect_byte(&mut self, want: u8, msg: &'static str) -> Result<(), CompileError> {
        if self.peek() == Some(want) {
            self.pos += 1;
            Ok(())
        } else {
            Err(self.syn(msg))
        }
    }
    #[inline]
    fn next_char(&mut self) -> char {
        let ch = self.src[self.pos..].chars().next().unwrap();
        self.pos += ch.len_utf8();
        ch
    }

    fn skip_comments(&mut self) {
        while self.peek() == Some(b'/') && self.bytes.get(self.pos + 1) == Some(&b'*') {
            self.pos += 2;
            while self.pos + 1 < self.bytes.len()
                && !(self.bytes[self.pos] == b'*' && self.bytes[self.pos + 1] == b'/')
            {
                self.pos += 1;
            }
            self.pos = (self.pos + 2).min(self.bytes.len());
        }
    }

    fn skip_ws(&mut self) -> bool {
        let mut saw_ws = false;
        while let Some(b) = self.peek() {
            if is_css_ws(b) {
                saw_ws = true;
                self.pos += 1;
            } else if b == b'/' && self.bytes.get(self.pos + 1) == Some(&b'*') {
                self.skip_comments();
            } else {
                break;
            }
        }
        saw_ws
    }

    fn parse_selector_list(&mut self, rel: bool) -> Result<Vec<Complex>, CompileError> {
        self.depth += 1;
        if self.depth > self.opts.max_depth {
            return Err(CompileError::new(
                self.pos,
                CompileErrorKind::Depth,
                "CSS max depth",
            ));
        }
        let mut list = Vec::new();
        loop {
            self.skip_ws();
            list.push(self.parse_complex(rel)?);
            self.skip_ws();
            if self.peek() != Some(b',') {
                break;
            }
            self.pos += 1;
        }
        self.depth -= 1;
        Ok(list)
    }

    fn take_comb(&mut self) -> Option<Comb> {
        let c = match self.peek() {
            Some(b'>') => Comb::Child,
            Some(b'+') => Comb::Next,
            Some(b'~') => Comb::Subseq,
            _ => return None,
        };
        self.pos += 1;
        self.skip_ws();
        Some(c)
    }

    fn parse_complex(&mut self, rel: bool) -> Result<Complex, CompileError> {
        let leading = rel.then(|| self.take_comb()).flatten();
        let first = self.parse_compound()?;
        let mut rest = Vec::new();
        loop {
            let ws = self.skip_ws();
            let Some(cb) = self.take_comb().or_else(|| {
                (ws && !matches!(self.peek(), None | Some(b',' | b')'))).then_some(Comb::Desc)
            }) else {
                break;
            };
            rest.push((cb, self.parse_compound()?));
        }
        Ok(Complex {
            leading,
            first,
            rest,
        })
    }

    fn parse_compound(&mut self) -> Result<Compound, CompileError> {
        let elem = if matches!(self.peek(), Some(b'*' | b'|' | b'\\' | b'_' | b'-'))
            || self
                .peek()
                .is_some_and(|b| b.is_ascii_alphabetic() || b >= 0x80)
        {
            let (ns_uri, ns_any, local) = self.parse_qname(true)?;
            let fold = self.opts.html_mode && (ns_any || ns_uri.as_deref() == Some(HTML_NS_URI));
            Some(NodeTest::element(ns_uri, ns_any, local, fold))
        } else {
            None
        };
        let mut preds = Vec::new();
        while let Some(c) = self.peek() {
            match c {
                b'/' if self.bytes.get(self.pos + 1) == Some(&b'*') => {
                    self.skip_comments();
                }
                b'.' => {
                    self.pos += 1;
                    preds.push(NavPred::Class(self.parse_ident()?));
                }
                b'#' => {
                    self.pos += 1;
                    preds.push(NavPred::Id(self.parse_ident()?));
                }
                b'[' => preds.push(self.parse_attr()?),
                b':' => {
                    self.pos += 1;
                    if self.peek() == Some(b':') {
                        return Err(self.syn("pseudo-elements not supported"));
                    }
                    preds.push(self.parse_pseudo()?);
                }
                _ => break,
            }
        }
        if elem.is_none() && preds.is_empty() {
            return Err(self.syn("expected CSS selector"));
        }
        let elem = elem.unwrap_or_else(|| {
            let (ns, any) = self.default_ns();
            NodeTest::element(ns, any, None, false)
        });
        Ok(Compound { elem, preds })
    }

    fn default_ns(&self) -> (Option<String>, bool) {
        match &self.opts.default_namespace {
            Some(u) => (Some(u.clone()), false),
            None => (None, true),
        }
    }

    fn parse_qname(
        &mut self,
        is_elem: bool,
    ) -> Result<(Option<String>, bool, Option<String>), CompileError> {
        let local_or_star = |p: &mut Self| -> Result<Option<String>, CompileError> {
            if is_elem && p.peek() == Some(b'*') {
                p.pos += 1;
                Ok(None)
            } else {
                Ok(Some(p.parse_ident()?))
            }
        };
        if self.peek() == Some(b'|') {
            self.pos += 1;
            return Ok((None, false, local_or_star(self)?));
        }
        if self.peek() == Some(b'*') {
            self.pos += 1;
            if self.peek() == Some(b'|') {
                self.pos += 1;
                return Ok((None, true, local_or_star(self)?));
            }
            if !is_elem {
                return Err(self.syn("'*' invalid as attribute name"));
            }
            let (ns, any) = self.default_ns();
            return Ok((ns, any, None));
        }
        let first = self.parse_ident()?;
        if self.peek() == Some(b'|') && self.bytes.get(self.pos + 1) != Some(&b'=') {
            self.pos += 1;
            let uri = self
                .opts
                .namespaces
                .iter()
                .find(|(p, _)| *p == first)
                .map(|(_, u)| u.clone())
                .ok_or_else(|| {
                    CompileError::new(
                        self.pos,
                        CompileErrorKind::Semantic,
                        "undeclared CSS namespace",
                    )
                })?;
            return Ok((Some(uri), false, local_or_star(self)?));
        }
        let (ns, any) = if is_elem {
            self.default_ns()
        } else {
            (None, false)
        };
        Ok((ns, any, Some(first)))
    }

    fn parse_attr(&mut self) -> Result<NavPred, CompileError> {
        self.pos += 1;
        self.skip_ws();
        let (ns_uri, ns_any, local) = self.parse_qname(false)?;
        let name_str = local.ok_or_else(|| self.syn("expected attribute name"))?;
        self.skip_ws();
        let (op, value, case) = if self.peek() == Some(b']') {
            (AttrOp::Exists, String::new(), AttrCase::HtmlAuto)
        } else {
            let (op, step) = match (self.peek(), self.bytes.get(self.pos + 1).copied()) {
                (Some(b'='), _) => (AttrOp::Eq, 1),
                (Some(b'~'), Some(b'=')) => (AttrOp::Includes, 2),
                (Some(b'|'), Some(b'=')) => (AttrOp::DashMatch, 2),
                (Some(b'^'), Some(b'=')) => (AttrOp::Prefix, 2),
                (Some(b'$'), Some(b'=')) => (AttrOp::Suffix, 2),
                (Some(b'*'), Some(b'=')) => (AttrOp::Substring, 2),
                _ => return Err(self.syn("expected attribute operator or ']'")),
            };
            self.pos += step;
            self.skip_ws();
            let val = if matches!(self.peek(), Some(b'"' | b'\'')) {
                self.parse_str()?
            } else {
                self.parse_ident()?
            };
            self.skip_ws();
            let case = match self.peek().map(|b| b.to_ascii_lowercase()) {
                Some(b'i') => AttrCase::Insensitive,
                Some(b's') => AttrCase::Sensitive,
                _ => AttrCase::HtmlAuto,
            };
            if case != AttrCase::HtmlAuto {
                self.pos += 1;
                self.skip_ws();
            }
            (op, val, case)
        };
        self.expect_byte(b']', "expected ']'")?;
        let fold = self.opts.html_mode && (ns_any || ns_uri.is_none());
        Ok(NavPred::AttrMatch {
            name: NameTest::new(ns_uri, ns_any, Some(name_str), fold),
            op,
            value,
            case,
        })
    }

    fn parse_pseudo(&mut self) -> Result<NavPred, CompileError> {
        let off = self.pos;
        let lower = self.parse_ident()?.to_ascii_lowercase();
        if self.peek() != Some(b'(') {
            return Ok(NavPred::CssPseudo(match lower.as_str() {
                "root" => CssPseudo::Root,
                "empty" => CssPseudo::Empty,
                "first-child" => CssPseudo::FirstChild,
                "last-child" => CssPseudo::LastChild,
                "only-child" => CssPseudo::OnlyChild,
                "first-of-type" => CssPseudo::FirstOfType,
                "last-of-type" => CssPseudo::LastOfType,
                "only-of-type" => CssPseudo::OnlyOfType,
                "checked" => CssPseudo::Checked,
                "disabled" => CssPseudo::Disabled,
                "enabled" => CssPseudo::Enabled,
                _ => return Err(syn(off, "unknown CSS pseudo-class")),
            }));
        }
        self.pos += 1;
        self.skip_ws();
        let pred = match lower.as_str() {
            "is" | "where" | "not" => {
                let p = list_to_pred(&self.parse_selector_list(false)?, self.opts);
                if lower == "not" {
                    NavPred::Not(Box::new(p))
                } else {
                    p
                }
            }
            "has" => {
                let items = self
                    .parse_selector_list(true)?
                    .iter()
                    .map(|c| NavPred::RelativeHas {
                        scope: match c.leading {
                            Some(Comb::Child) => HasScope::Child,
                            Some(Comb::Next) => HasScope::NextSibling,
                            Some(Comb::Subseq) => HasScope::SubsequentSibling,
                            _ => HasScope::Descendant,
                        },
                        sub: compile_complex(c, self.opts, false),
                    })
                    .collect();
                fold_balanced(items, NavPred::Or, NavPred::Bool(false))
            }
            "nth-child" | "nth-last-child" | "nth-of-type" | "nth-last-of-type" => {
                let (a, b) = self.parse_an_plus_b()?;
                let from_end = lower.starts_with("nth-last-");
                if lower.ends_with("-of-type") {
                    NavPred::CssPseudo(CssPseudo::NthOfType { a, b, from_end })
                } else {
                    let before = self.pos;
                    self.skip_ws();
                    let of_filter = (self.pos > before && self.peek_word_ci(b"of"))
                        .then(|| {
                            self.pos += 2;
                            self.skip_ws();
                            Ok(Box::new(list_to_pred(
                                &self.parse_selector_list(false)?,
                                self.opts,
                            )))
                        })
                        .transpose()?;
                    NavPred::CssPseudo(CssPseudo::NthChild {
                        a,
                        b,
                        from_end,
                        of_filter,
                    })
                }
            }
            "contains" | "icontains" | "direct-contains" | "direct-icontains" => {
                let text = if matches!(self.peek(), Some(b'"' | b'\'')) {
                    self.parse_str()?
                } else {
                    let s0 = self.pos;
                    while self.peek().is_some_and(|b| b != b')') {
                        self.pos += 1;
                    }
                    String::from(self.src[s0..self.pos].trim())
                };
                NavPred::CssPseudo(match lower.as_str() {
                    "contains" => CssPseudo::Contains(text),
                    "icontains" => CssPseudo::IContains(text),
                    "direct-contains" => CssPseudo::DirectContains(text),
                    _ => CssPseudo::DirectIContains(text),
                })
            }
            "matches" => self.parse_matches_pseudo(off)?,
            _ => return Err(syn(off, "unknown functional pseudo-class")),
        };
        self.skip_ws();
        self.expect_byte(b')', "expected ')'")?;
        Ok(pred)
    }

    fn parse_matches_pseudo(&mut self, off: usize) -> Result<NavPred, CompileError> {
        if self.peek() != Some(b'/') {
            return Err(self.syn("expected '/pattern/flags' inside :matches()"));
        }
        self.pos += 1;
        let pat_start = self.pos;
        let mut pat = String::new();
        let mut closed = false;
        while self.pos < self.bytes.len() {
            let b = self.bytes[self.pos];
            if b == b'\\' && self.pos + 1 < self.bytes.len() {
                let next = self.bytes[self.pos + 1];
                if next == b'/' {
                    pat.push('/');
                    self.pos += 2;
                    continue;
                }
                let ch = self.src[self.pos + 1..].chars().next().unwrap();
                pat.push('\\');
                pat.push(ch);
                self.pos += 1 + ch.len_utf8();
                continue;
            }
            if b == b'/' {
                self.pos += 1;
                closed = true;
                break;
            }
            let ch = self.src[self.pos..].chars().next().unwrap();
            pat.push(ch);
            self.pos += ch.len_utf8();
        }
        if !closed {
            return Err(syn(pat_start, "unterminated regex literal in :matches()"));
        }
        let mut case_insensitive = false;
        let mut dot_all = false;
        let mut multiline = false;
        while let Some(b) = self.peek() {
            if is_css_ws(b) || b == b')' {
                break;
            }
            match b {
                b'i' => case_insensitive = true,
                b's' => dot_all = true,
                b'm' => multiline = true,
                _ => {
                    return Err(CompileError::new(
                        self.pos,
                        CompileErrorKind::Semantic,
                        "unsupported regex flag in :matches() (allowed: i, s, m)",
                    ));
                }
            }
            self.pos += 1;
        }
        if crate::ir::nav::compile_css_regex(&pat, case_insensitive, dot_all, multiline).is_none() {
            return Err(CompileError::new(
                off,
                CompileErrorKind::Semantic,
                "invalid regex pattern in :matches()",
            ));
        }
        Ok(NavPred::CssPseudo(CssPseudo::Matches {
            pattern: pat,
            case_insensitive,
            dot_all,
            multiline,
        }))
    }

    fn peek_word_ci(&self, kw: &[u8]) -> bool {
        let rest = &self.bytes[self.pos..];
        rest.len() >= kw.len()
            && rest[..kw.len()].eq_ignore_ascii_case(kw)
            && !rest
                .get(kw.len())
                .is_some_and(|b| b.is_ascii_alphanumeric() || *b == b'-' || *b == b'_')
    }

    fn parse_uint_i32(&mut self) -> Result<Option<i32>, CompileError> {
        let (d0, mut num) = (self.pos, 0i32);
        while let Some(b) = self.peek().filter(u8::is_ascii_digit) {
            num = num
                .checked_mul(10)
                .and_then(|v| v.checked_add(i32::from(b - b'0')))
                .ok_or_else(|| self.syn("An+B overflow"))?;
            self.pos += 1;
        }
        Ok((self.pos > d0).then_some(num))
    }

    fn eat_sign(&mut self) -> Option<i32> {
        let s = match self.peek()? {
            b'+' => 1,
            b'-' => -1,
            _ => return None,
        };
        self.pos += 1;
        Some(s)
    }

    fn parse_an_plus_b(&mut self) -> Result<(i32, i32), CompileError> {
        self.skip_ws();
        for (kw, ab) in [(b"odd".as_slice(), (2, 1)), (b"even", (2, 0))] {
            if self.peek_word_ci(kw) {
                self.pos += kw.len();
                return Ok(ab);
            }
        }
        let (sign, num) = (self.eat_sign().unwrap_or(1), self.parse_uint_i32()?);
        if !matches!(self.peek(), Some(b'n' | b'N')) {
            return num
                .map(|v| (0, sign * v))
                .ok_or_else(|| self.syn("invalid An+B"));
        }
        self.pos += 1;
        let a = sign * num.unwrap_or(1);
        let after_n = self.pos;
        self.skip_ws();
        let Some(b_sign) = self.eat_sign() else {
            self.pos = after_n;
            return Ok((a, 0));
        };
        self.skip_ws();
        let b = self
            .parse_uint_i32()?
            .ok_or_else(|| self.syn("expected integer in An+B"))?;
        Ok((a, b_sign * b))
    }

    fn parse_ident(&mut self) -> Result<String, CompileError> {
        let mut out = String::new();
        while let Some(b) = self.peek() {
            if b == b'\\' {
                out.push(self.parse_escape()?);
            } else if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_') || b >= 0x80 {
                let ch = self.next_char();
                out.push(ch);
            } else {
                break;
            }
        }
        if out.is_empty() {
            Err(self.syn("expected CSS identifier"))
        } else {
            Ok(out)
        }
    }

    fn parse_str(&mut self) -> Result<String, CompileError> {
        let q = self.peek().ok_or_else(|| self.syn("expected string"))?;
        self.pos += 1;
        let mut out = String::new();
        while let Some(b) = self.peek() {
            if b == q {
                self.pos += 1;
                return Ok(out);
            }
            if matches!(b, b'\n' | b'\r' | 0x0C) {
                return Err(self.syn("unescaped newline in CSS string"));
            }
            if b == b'\\' {
                match self.bytes.get(self.pos + 1).copied() {
                    Some(b'\n' | 0x0C) => {
                        self.pos += 2;
                        continue;
                    }
                    Some(b'\r') => {
                        self.pos += 2 + usize::from(self.bytes.get(self.pos + 2) == Some(&b'\n'));
                        continue;
                    }
                    _ => out.push(self.parse_escape()?),
                }
            } else {
                let ch = self.next_char();
                out.push(ch);
            }
        }
        Err(self.syn("unterminated CSS string"))
    }

    fn parse_escape(&mut self) -> Result<char, CompileError> {
        self.pos += 1;
        let b = self.peek().ok_or_else(|| self.syn("unterminated escape"))?;
        if matches!(b, b'\n' | b'\r' | 0x0C) {
            return Err(self.syn("invalid newline escape in CSS"));
        }
        if !b.is_ascii_hexdigit() {
            return Ok(self.next_char());
        }
        let (mut val, mut cnt) = (0u32, 0);
        while cnt < 6
            && let Some(d) = self.peek().and_then(hex_nib)
        {
            self.pos += 1;
            val = (val << 4) | u32::from(d);
            cnt += 1;
        }
        if self.peek().is_some_and(is_css_ws) {
            self.pos += 1 + usize::from(
                self.peek() == Some(b'\r') && self.bytes.get(self.pos + 1) == Some(&b'\n'),
            );
        }
        Ok(char::from_u32(val)
            .filter(|&c| c != '\0')
            .unwrap_or('\u{FFFD}'))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn css_comments_nth_of_strings_namespaces_and_balanced_lists() {
        // Comments must not act as descendant combinators.
        let p = compile("a/*c*/.cls").unwrap();
        assert_eq!(p.ops.len(), 3);
        assert!(matches!(
            p.ops[1],
            NavOp::Step {
                axis: NavAxis::Descendant,
                ..
            }
        ));
        assert!(matches!(&p.ops[2], NavOp::Filter(NavPred::Class(c)) if c == "cls"));
        assert!(compile("div/*c*/span").is_err());

        // `:nth-child(An+B of S)` requires whitespace or a comment separator before `of`.
        assert!(compile(":nth-child(2n of .a)").is_ok());
        assert!(compile(":nth-child(2nof .a)").is_err());
        assert!(compile(":nth-child(2of .a)").is_err());
        assert!(compile(":nth-child(2n+1of .a)").is_err());
        assert!(compile(":nth-child(2n/*c*/of .a)").is_ok());
        assert!(compile(":nth-child(2n /*c*/ of .a)").is_ok());

        // Unescaped newlines in strings fail; backslash-newline is line continuation in strings
        // and a syntax error in escapes outside strings.
        assert!(compile("[a=\"x\ny\"]").is_err());
        assert!(compile("[a=\"x\ry\"]").is_err());
        assert!(compile("[a=\"x\x0Cy\"]").is_err());
        assert!(compile(".\\\na").is_err());
        assert!(compile(".\\\ra").is_err());
        assert!(compile(".\\\x0Ca").is_err());
        for src in [
            "[a=\"x\\\ny\"]",
            "[a=\"x\\\r\ny\"]",
            "[a=\"x\\\ry\"]",
            "[a=\"x\\\x0Cy\"]",
        ] {
            let cont = compile(src).unwrap();
            assert!(
                matches!(
                    cont.ops.last(),
                    Some(NavOp::Filter(NavPred::AttrMatch { value, .. })) if value == "xy"
                ),
                "line continuation case: {src:?}"
            );
        }

        // HTML case folding for `html|DIV` and `[*|HREF]`.
        let opts = CssOptions {
            namespaces: vec![(String::from("html"), String::from(HTML_NS_URI))],
            ..CssOptions::default()
        };
        let html_div = compile_with_options("html|DIV", &opts).unwrap();
        assert!(matches!(
            &html_div.ops[1],
            NavOp::Step { test: NodeTest::Element(nt), .. } if nt.ascii_ci
        ));
        let any_href = compile_with_options("[*|HREF]", &opts).unwrap();
        assert!(matches!(
            &any_href.ops[2],
            NavOp::Filter(NavPred::AttrMatch { name, .. }) if name.ns_any && name.ascii_ci
        ));

        // Balanced reduction avoids stack overflow on 50k items inside `:is(...)`.
        let mut big = String::with_capacity(100_016);
        big.push_str(":is(a");
        for _ in 1..50_000 {
            big.push_str(",a");
        }
        big.push(')');
        let big_plan = compile(&big).expect("50k :is() must compile without stack overflow");
        assert!(!big_plan.ops.is_empty());

        // Balanced folding in `compound_to_pred` and `:has(...)`.
        let mut big_compound = String::with_capacity(100_016);
        big_compound.push_str(":is(div");
        for _ in 0..50_000 {
            big_compound.push_str(".a");
        }
        big_compound.push(')');
        let big_compound_plan =
            compile(&big_compound).expect("50k compound preds must compile without stack overflow");
        assert!(!big_compound_plan.ops.is_empty());

        let mut big_has = String::with_capacity(100_016);
        big_has.push_str(":has(a");
        for _ in 1..50_000 {
            big_has.push_str(",a");
        }
        big_has.push(')');
        let big_has_plan =
            compile(&big_has).expect("50k :has() items must compile without stack overflow");
        assert!(!big_has_plan.ops.is_empty());
    }

    #[test]
    fn split_css_trailing_embeds_skips_matches_regex_literals() {
        let (sel, embeds) = split_css_trailing_embeds("section:matches(/a\\/*b/) ~jq{.}", 16)
            .expect("escaped slash and comment-like sequence inside :matches regex");
        assert_eq!(sel, "section:matches(/a\\/*b/)");
        assert_eq!(embeds.len(), 1);

        let (sel, embeds) = split_css_trailing_embeds("section:matches(/a/*b/) ~jq{.}", 16)
            .expect("comment-like sequence inside :matches regex");
        assert_eq!(sel, "section:matches(/a/*b/)");
        assert_eq!(embeds.len(), 1);

        let (sel, embeds) =
            split_css_trailing_embeds("section:matches(/*note*/ /don't/) ~jq{.}", 16)
                .expect("comment and quote inside :matches regex");
        assert_eq!(sel, "section:matches(/*note*/ /don't/)");
        assert_eq!(embeds.len(), 1);

        let (sel, embeds) = split_css_trailing_embeds("section:matches(/*c*/ /foo) ~jq{bar}/)", 16)
            .expect("comment, paren, and embed-like sequence inside :matches regex");
        assert_eq!(sel, "section:matches(/*c*/ /foo) ~jq{bar}/)");
        assert!(embeds.is_empty());
    }
}
