//! W3C XML 1.0 Document Type Definition (DTD) parser, compiler, and internal subset validator
//! (`#![no_std] + alloc`, `#![forbid(unsafe_code)]`, `#![deny(missing_docs)]`).

#![forbid(unsafe_code)]
#![deny(missing_docs)]

use alloc::collections::{BTreeMap, BTreeSet};
use alloc::{format, string::String, vec::Vec};

use crate::host::CancelToken;

use super::ir::{
    ArraySpec, NodeKind, SchemaDoc, SchemaLiteral as Lit, SchemaNode, SchemaNodeId as Nid,
    SchemaType as Ty, StrSpec, StringFormat as Fmt, SymbolId, WhiteSpaceMode as Ws, XsdAttrUse,
    XsdAttrUseKind as Use, XsdComplexSpec, XsdContentModel as Cm, XsdElemSpec, XsdProcessContents,
    XsdSimpleSpec, XsdSimpleVariety as Var, XsdWildcard, XsdWildcardNs, to_u32,
};
use super::parse_xsd::{Particle, ParticleKind as Pk, compile_particle_automaton};
use super::validate::{cancelled_report, xml_name_ch, xml_name_start};
use super::{
    ExecTier, SchemaDialect as Dia, SchemaError as Err, SchemaLoadOptions, ValidateOptions,
    ValidateScratch, ValidationReport, validate_xml_bytes_with_cancel,
};

type Res<T> = Result<T, Err>;
type DtSpan = (usize, usize, (usize, usize), Option<(usize, usize)>, bool);
const MAX_PE_DEPTH: usize = 32;
const MAX_DTD_STEPS: usize = 2_000_000;

macro_rules! ensure {
    ($c:expr, $e:expr) => {
        if !$c {
            return Err($e);
        }
    };
}
const fn is_ws(b: u8) -> bool {
    matches!(b, b' ' | b'\t' | b'\r' | b'\n')
}
fn syn(m: impl Into<String>) -> Err {
    Err::Syntax {
        dialect: Dia::XmlDtd,
        offset: 0,
        message: m.into(),
    }
}
fn lim(limit: &'static str) -> Err {
    Err::LimitExceeded { limit }
}
fn unsup(f: &'static str, d: impl Into<String>) -> Err {
    Err::UnsupportedDialectFeature {
        dialect: Dia::XmlDtd,
        feature: f,
        detail: d.into(),
    }
}
fn unres(uri: String) -> Err {
    Err::UnresolvedRef { uri }
}
fn part(min: u32, max: Option<u32>, kind: Pk) -> Particle {
    Particle { min, max, kind }
}

// --- Internal <!DOCTYPE root [...]> scanner ---

fn find_doctype_span(x: &[u8]) -> Option<DtSpan> {
    let ws = |i: usize| {
        x[i..]
            .iter()
            .position(|&b| !is_ws(b))
            .map_or(x.len(), |p| i + p)
    };
    let sq = |i: usize| {
        let q = *x.get(i).filter(|&&b| b == b'"' || b == b'\'')?;
        Some(i + 2 + x[i + 1..].iter().position(|&b| b == q)?)
    };
    let to = |i, d: &[u8]| Some(i + d.len() + x.get(i..)?.windows(d.len()).position(|w| w == d)?);
    let mut i = usize::from(x.starts_with(&[0xEF, 0xBB, 0xBF])) * 3;
    loop {
        i = ws(i);
        let r = x.get(i..)?;
        match r {
            _ if r.starts_with(b"<!--") => i = to(i + 4, b"-->")?,
            _ if r.starts_with(b"<?") => i = to(i + 2, b"?>")?,
            _ if r.starts_with(b"<!DOCTYPE") && x.get(i + 9).is_some_and(|&b| is_ws(b)) => break,
            _ => return None,
        }
    }
    let (start, r0) = (i, ws(i + 9));
    let end = |&b: &u8| is_ws(b) || b == b'[' || b == b'>';
    let r1 = r0 + x[r0..].iter().position(end)?;
    i = (r1 > r0).then_some(ws(r1))?;
    let ext = matches!(x.get(i..i + 6), Some(b"SYSTEM" | b"PUBLIC"))
        && x.get(i + 6).is_some_and(|&b| is_ws(b));
    if ext {
        let p = x[i] == b'P';
        i = ws(sq(ws(i + 6))?);
        if p {
            i = ws(sq(i)?);
        }
    }
    let mut sub = None;
    if x.get(i) == Some(&b'[') {
        let s0 = i + 1;
        i = s0;
        while *x.get(i)? != b']' {
            i = match x[i] {
                b'"' | b'\'' => sq(i)?,
                b'<' if x[i..].starts_with(b"<!--") => to(i + 4, b"-->")?,
                b'<' if x[i..].starts_with(b"<?") => to(i + 2, b"?>")?,
                _ => i + 1,
            };
        }
        sub = Some((s0, i));
        i = ws(i + 1);
    }
    (x.get(i) == Some(&b'>')).then_some((start, i + 1, (r0, r1), sub, ext))
}

/// Extracts the raw internal DTD subset bytes inside `<!DOCTYPE root [...]>` from an XML document.
#[must_use]
pub fn extract_internal_dtd_subset(xml: &[u8]) -> Option<&[u8]> {
    let (s, e) = find_doctype_span(xml)?.3?;
    Some(&xml[s..e])
}
/// Replaces any `<!DOCTYPE ...>` declaration bytes with spaces (preserving `\n` and byte offsets)
/// so XML parsers without DTD support can validate the document body against a compiled DTD schema.
#[must_use]
pub(crate) fn strip_doctype_preserving_offsets(xml: &[u8]) -> Option<Vec<u8>> {
    let (s, e, _, _, _) = find_doctype_span(xml)?;
    let mut out = xml.to_vec();
    for b in &mut out[s..e] {
        *b = if *b == b'\n' { b'\n' } else { b' ' };
    }
    Some(out)
}

// --- Single-Pass DTD Parser & Direct SchemaDoc Compiler ---

#[derive(Default)]
struct Dtd {
    stack: Vec<u8>,
    doc: SchemaDoc,
    empty_sym: SymbolId,
    pcdata_ty: Nid,
    pe_map: BTreeMap<String, Vec<u8>>,
    notations: BTreeSet<String>,
    not_refs: Vec<String>,
    elems: BTreeMap<String, (Nid, Option<usize>, bool)>,
    attrs: BTreeMap<String, Vec<XsdAttrUse>>,
    limits: (usize, usize, usize),
    cnt: (usize, usize, usize, usize),
}

impl Dtd {
    fn peek_raw(&mut self) -> Option<u8> {
        while self.stack.last() == Some(&0) {
            self.stack.pop();
            self.cnt.0 = self.cnt.0.saturating_sub(1);
        }
        self.stack.last().copied()
    }
    fn bump(&mut self) -> Option<u8> {
        self.peek_raw()?;
        self.stack.pop()
    }
    fn raw_tok(&mut self, nm: bool) -> String {
        let mut out = String::new();
        while let Some(b) = self.peek_raw() {
            let (mut c, mut l) = (b as char, 1);
            if b >= 0x80 {
                l = (b.leading_ones() as usize).clamp(2, 4);
                let n = self.stack.len();
                let t = [0, 1, 2, 3].map(|i| *self.stack.get(n.wrapping_sub(1 + i)).unwrap_or(&0));
                let Some(ch) = core::str::from_utf8(&t[..l])
                    .ok()
                    .and_then(|s| s.chars().next())
                else {
                    break;
                };
                c = ch;
            }
            let ok = (!out.is_empty() || nm) && xml_name_ch(c) || xml_name_start(c, true);
            if !ok {
                break;
            }
            out.push(c);
            self.stack.truncate(self.stack.len() - l);
        }
        out
    }
    fn lookup_pe(&mut self) -> Res<Vec<u8>> {
        let n = self.raw_tok(false);
        ensure!(!n.is_empty() && self.bump() == Some(b';'), syn("bad PE"));
        let b = self
            .pe_map
            .get(&n)
            .cloned()
            .ok_or_else(|| unres(format!("%{n};")))?;
        self.cnt.1 = self.cnt.1.saturating_add(b.len());
        ensure!(self.cnt.1 <= self.limits.2, lim("DTD PE size"));
        Ok(b)
    }
    fn peek(&mut self) -> Res<Option<u8>> {
        loop {
            let Some(b) = self.peek_raw() else {
                return Ok(None);
            };
            let nb = self.stack.len().checked_sub(2).map_or(0, |i| self.stack[i]);
            let is_ns = nb.is_ascii_alphabetic() || matches!(nb, b'_' | b':') || nb >= 0x80;
            if b != b'%' || !is_ns {
                return Ok(Some(b));
            }
            self.bump();
            let body = self.lookup_pe()?;
            let max_d = self.limits.0.min(MAX_PE_DEPTH);
            ensure!(self.cnt.0 < max_d, lim("DTD PE depth"));
            self.cnt.0 += 1;
            self.stack.extend([0u8, b' ']);
            self.stack.extend(body.iter().rev());
            self.stack.push(b' ');
        }
    }
    fn eat(&mut self, b: u8) -> Res<bool> {
        Ok(self.peek()? == Some(b) && self.bump().is_some())
    }
    fn ws(&mut self, req: bool) -> Res<bool> {
        let mut had = false;
        while self.peek()?.is_some_and(is_ws) {
            self.bump();
            had = true;
        }
        ensure!(!req || had, syn("ws required"));
        Ok(had)
    }
    fn tok(&mut self, nm: bool, m: &'static str) -> Res<String> {
        let _ = self.peek()?;
        let t = self.raw_tok(nm);
        ensure!(!t.is_empty(), syn(m));
        Ok(t)
    }
    fn quoted(&mut self, pe: bool) -> Res<String> {
        let Some(q @ (b'"' | b'\'')) = self.peek()? else {
            return Err(syn("quote"));
        };
        self.bump();
        let mut buf = Vec::new();
        while let Some(b) = self.bump() {
            if b == q {
                return String::from_utf8(buf).map_err(|_| syn("UTF-8"));
            }
            if pe && b == b'%' {
                buf.extend_from_slice(&self.lookup_pe()?);
            } else {
                buf.push(b);
            }
        }
        Err(syn("unterminated literal"))
    }
    fn ext_id(&mut self, pub_ok: bool) -> Res<bool> {
        let kw = self.tok(false, "SYSTEM/PUBLIC")?;
        ensure!(kw == "SYSTEM" || kw == "PUBLIC", syn("SYSTEM/PUBLIC"));
        self.ws(true)?;
        self.quoted(false)?;
        let ws = self.ws(false)?;
        if kw == "PUBLIC" && matches!(self.peek()?, Some(b'"' | b'\'')) {
            self.quoted(false)?;
            return self.ws(false);
        }
        ensure!(kw == "SYSTEM" || pub_ok, syn("PUBLIC needs system"));
        Ok(ws)
    }
    fn slot(&mut self, name: &str, mref: bool) -> Res<Nid> {
        if let Some(s) = self.elems.get_mut(name) {
            s.2 |= mref;
            return Ok(s.0);
        }
        self.doc.check_node_budget(self.limits.1)?;
        let node = self.doc.push_true()?;
        self.elems.insert(String::from(name), (node, None, mref));
        Ok(node)
    }
    fn elem_part(&mut self, nm: &str, owner: &str, mn: u32, mx: Option<u32>) -> Res<Particle> {
        let node = self.slot(nm, nm != owner)?;
        let qname = self.doc.intern_qname("", nm);
        Ok(part(mn, mx, Pk::Elem { qname, node }))
    }
    fn parse_all(&mut self) -> Res<()> {
        'top: loop {
            self.ws(false)?;
            if self.peek()?.is_none() {
                return Ok(());
            }
            self.cnt.3 += 1;
            ensure!(self.cnt.3 <= MAX_DTD_STEPS, lim("DTD steps"));
            ensure!(self.eat(b'<')?, syn("expected '<'"));
            match self.bump() {
                Some(b'?') => {
                    while let Some(b) = self.bump() {
                        if b == b'?' && self.peek_raw() == Some(b'>') {
                            self.bump();
                            continue 'top;
                        }
                    }
                    return Err(syn("unterminated PI"));
                }
                Some(b'!') if self.peek_raw() == Some(b'-') => {
                    ensure!(self.bump() == Some(b'-') && self.eat(b'-')?, syn("<!--"));
                    while let Some(b) = self.bump() {
                        if b == b'-' && self.peek_raw() == Some(b'-') {
                            self.bump();
                            ensure!(self.bump() == Some(b'>'), syn("'--' in comment"));
                            continue 'top;
                        }
                    }
                    return Err(syn("unterminated comment"));
                }
                Some(b'!') => match self.tok(false, "DTD keyword")?.as_str() {
                    "ELEMENT" => self.parse_elem()?,
                    "ATTLIST" => self.parse_attlist()?,
                    "ENTITY" => self.parse_entity()?,
                    "NOTATION" => {
                        self.ws(true)?;
                        let n = self.tok(false, "notation")?;
                        self.ws(true)?;
                        self.ext_id(true)?;
                        ensure!(self.eat(b'>')?, syn("expected '>'"));
                        self.notations.insert(n);
                    }
                    kw => return Err(syn(format!("unknown DTD `{kw}`"))),
                },
                _ => return Err(syn("expected '<!' or '<?'")),
            }
        }
    }
    fn parse_elem(&mut self) -> Res<()> {
        self.ws(true)?;
        let name = self.tok(false, "element name")?;
        self.ws(true)?;
        let mut cx = XsdComplexSpec::default();
        let pm = if self.eat(b'(')? {
            self.ws(false)?;
            if self.eat(b'#')? {
                ensure!(self.tok(false, "PCDATA")? == "PCDATA", syn("#PCDATA"));
                self.ws(false)?;
                if self.eat(b')')? {
                    let _ = self.eat(b'*')?;
                    (cx.content_kind, cx.content_target) = (Cm::Simple, self.pcdata_ty.0);
                    None
                } else {
                    ensure!(self.eat(b'|')?, syn("'|'/')'"));
                    let mx = self.pipe_list(true)?;
                    ensure!(self.eat(b'*')?, syn("mixed needs '*'"));
                    let ks = mx.iter().map(|c| self.elem_part(c, &name, 1, Some(1)));
                    Some((part(0, None, Pk::Choice(ks.collect::<Res<_>>()?)), true))
                }
            } else {
                Some((self.cp_group(&name, 1)?, false))
            }
        } else {
            match self.tok(false, "EMPTY/ANY/'('")?.as_str() {
                "EMPTY" => None,
                "ANY" => {
                    let w = XsdWildcard {
                        ns: XsdWildcardNs::Any,
                        process: XsdProcessContents::Lax,
                    };
                    Some((part(0, None, Pk::Wildcard(w)), true))
                }
                x => return Err(syn(format!("bad content spec `{x}`"))),
            }
        };
        self.ws(false)?;
        ensure!(self.eat(b'>')?, syn("expected '>'"));
        if let Some((p, m)) = pm {
            let a = compile_particle_automaton(&self.doc, self.empty_sym, &p, &name)?;
            cx.content_target = to_u32(self.doc.automata.len(), "automata")?;
            self.doc.automata.push(a);
            (cx.is_mixed, cx.content_kind) = (m, if m { Cm::Mixed } else { Cm::ElementOnly });
        }
        let nid = self.slot(&name, false)?;
        ensure!(self.elems[&name].1.is_none(), Err::invalid(name, "dup"));
        self.doc.check_node_budget(self.limits.1)?;
        let cxi = self.doc.xsd_complex.len();
        let default_type = self.doc.push_xsd_complex(Ty::XML_ELEM, cx)?;
        let qname = self.doc.intern_qname("", &name);
        let ei = to_u32(self.doc.xsd_elems.len(), "elems")?;
        let es = XsdElemSpec {
            qname,
            default_type,
            fixed_val: None,
            nillable: false,
            abstract_elem: false,
        };
        self.doc.xsd_elems.push(es);
        self.doc.nodes[nid.0 as usize] = SchemaNode::new(NodeKind::XsdElement, Ty::XML_ELEM, ei, 0);
        self.elems.get_mut(&name).unwrap().1 = Some(cxi);
        Ok(())
    }
    fn occ(&mut self) -> Res<(u32, Option<u32>)> {
        let r = match self.peek()? {
            Some(b'?') => (0, Some(1)),
            Some(b'*') => (0, None),
            Some(b'+') => (1, None),
            _ => return Ok((1, Some(1))),
        };
        self.bump();
        Ok(r)
    }
    fn cp_group(&mut self, owner: &str, depth: usize) -> Res<Particle> {
        ensure!(depth <= self.limits.0, lim("DTD depth"));
        let (mut items, mut sep) = (Vec::new(), 0u8);
        loop {
            self.ws(false)?;
            self.cnt.2 += 1;
            ensure!(self.cnt.2 <= self.limits.1, lim("DTD nodes"));
            let item = if self.eat(b'(')? {
                self.cp_group(owner, depth + 1)?
            } else {
                let nm = self.tok(false, "element name")?;
                let (mn, mx) = self.occ()?;
                self.elem_part(&nm, owner, mn, mx)?
            };
            items.push(item);
            self.ws(false)?;
            if self.eat(b')')? {
                break;
            }
            match self.peek()? {
                Some(c @ (b',' | b'|')) if sep == 0 || sep == c => {
                    sep = c;
                    self.bump();
                }
                _ => return Err(syn("expected ',', '|', or ')'")),
            }
        }
        let (mn, mx) = self.occ()?;
        let k = [Pk::Sequence, Pk::Choice][usize::from(sep == b'|')](items);
        Ok(part(mn, mx, k))
    }
    fn pipe_list(&mut self, names: bool) -> Res<Vec<String>> {
        let (mut out, mut seen) = (Vec::new(), BTreeSet::new());
        loop {
            self.ws(false)?;
            let item = self.tok(!names, "token")?;
            ensure!(seen.insert(item.clone()), Err::invalid(item, "dup token"));
            out.push(item);
            self.ws(false)?;
            if !self.eat(b'|')? {
                ensure!(self.eat(b')')?, syn("expected '|'/')'"));
                return Ok(out);
            }
        }
    }
    fn ty(&mut self, fmt: Option<Fmt>, list: bool, evs: Option<&[String]>) -> Res<Nid> {
        let mut sp = XsdSimpleSpec {
            whitespace: [Ws::Collapse, Ws::Replace][usize::from(fmt.is_none() && evs.is_none())],
            ..XsdSimpleSpec::default()
        };
        if let Some(vs) = evs {
            let ls = vs.iter().cloned().map(Lit::String).collect();
            sp.facets = Some(self.doc.push_enum(Ty::STRING, ls)?);
        } else if list {
            let it = self.ty(fmt, false, None)?;
            (sp.variety, sp.item_type) = (Var::List, Some(it));
            let mut a = ArraySpec::default();
            (a.items, a.min_items) = (Some(it), 1);
            sp.facets = Some(self.doc.push_arr(Ty::ARRAY, a, 0)?);
        } else if let Some(f) = fmt {
            let mut ss = StrSpec::default();
            (ss.format, ss.assert_format, ss.whitespace) = (Some(f as u16), true, sp.whitespace);
            sp.facets = Some(self.doc.push_str(Ty::STRING, ss)?);
        }
        self.doc.push_xsd_simple(Ty::STRING, sp)
    }
    fn parse_attlist(&mut self) -> Res<()> {
        self.ws(true)?;
        let elem = self.tok(false, "ATTLIST element")?;
        loop {
            let ws = self.ws(false)?;
            if self.eat(b'>')? {
                return Ok(());
            }
            ensure!(ws, syn("ws before attr"));
            let aname = self.tok(false, "attr name")?;
            self.ws(true)?;
            let (mut f, mut l, mut evs, mut cd, mut id) = (None, false, None, false, false);
            if self.eat(b'(')? {
                evs = Some(self.pipe_list(false)?);
            } else {
                match self.tok(false, "attr type")?.as_str() {
                    "CDATA" => cd = true,
                    "ID" => (f, id) = (Some(Fmt::XmlNCName), true),
                    "IDREF" | "ENTITY" => f = Some(Fmt::XmlNCName),
                    "NMTOKEN" => f = Some(Fmt::XmlNMToken),
                    "IDREFS" | "ENTITIES" => (f, l) = (Some(Fmt::XmlNCName), true),
                    "NMTOKENS" => (f, l) = (Some(Fmt::XmlNMToken), true),
                    "NOTATION" => {
                        self.ws(true)?;
                        ensure!(self.eat(b'(')?, syn("expected '('"));
                        let vs = self.pipe_list(true)?;
                        self.not_refs.extend(vs.iter().cloned());
                        evs = Some(vs);
                    }
                    kw => return Err(syn(format!("unknown attr `{kw}`"))),
                }
            }
            let ty = self.ty(f, l, evs.as_deref())?;
            self.ws(true)?;
            let (mut use_kind, mut fixed_val, mut val) = (Use::Optional, None, None);
            if !self.eat(b'#')? {
                val = Some((false, self.quoted(false)?));
            } else {
                match self.tok(false, "#DEFAULT")?.as_str() {
                    "REQUIRED" => use_kind = Use::Required,
                    "IMPLIED" => {}
                    "FIXED" => {
                        self.ws(true)?;
                        val = Some((true, self.quoted(false)?));
                    }
                    x => return Err(syn(format!("unknown `#{x}`"))),
                }
            }
            if let Some((is_fix, mut v)) = val {
                if !cd {
                    v = v.split_whitespace().collect::<Vec<_>>().join(" ");
                }
                ensure!(!id, Err::invalid(&aname, "ID cannot have default"));
                let ok = evs.as_ref().is_none_or(|vs| vs.contains(&v));
                ensure!(ok, Err::invalid(&aname, "not in enum"));
                if is_fix {
                    fixed_val = Some(self.doc.intern(&v));
                }
            }
            let qname = self.doc.intern_qname("", &aname);
            let list = self.attrs.entry(elem.clone()).or_default();
            if !list.iter().any(|a| a.qname == qname) {
                list.push(XsdAttrUse {
                    qname,
                    ty,
                    use_kind,
                    fixed_val,
                });
            }
        }
    }
    fn parse_entity(&mut self) -> Res<()> {
        self.ws(true)?;
        let pe = self.peek_raw() == Some(b'%') && self.bump().is_some();
        if pe {
            self.ws(true)?;
        }
        let name = self.tok(false, "entity name")?;
        self.ws(true)?;
        if matches!(self.peek()?, Some(b'"' | b'\'')) {
            let val = self.quoted(true)?;
            self.ws(false)?;
            ensure!(self.eat(b'>')?, syn("expected '>'"));
            if pe {
                self.pe_map.entry(name).or_insert_with(|| val.into_bytes());
            }
            return Ok(());
        }
        let ws = self.ext_id(false)?;
        if !pe && self.peek()? == Some(b'N') {
            ensure!(ws && self.tok(false, "NDATA")? == "NDATA", syn("NDATA"));
            self.ws(true)?;
            let nd = self.tok(false, "notation")?;
            self.not_refs.push(nd);
            self.ws(false)?;
            ensure!(self.eat(b'>')?, syn("expected '>'"));
            return Ok(());
        }
        let msg = format!("external `{name}` refused");
        Err(unsup("external-entity", msg))
    }
}

/// Parses and compiles a standalone W3C XML 1.0 DTD (or `<!DOCTYPE root [...]>` block) into a
/// compiled [`SchemaDoc`].
pub fn parse_dtd(src: &[u8], opts: &SchemaLoadOptions) -> Res<SchemaDoc> {
    let (body, root_name) = if let Some((_, _, (r0, r1), sub, ext)) = find_doctype_span(src) {
        let Some((s, e)) = sub else {
            ensure!(!ext, unsup("external-dtd", "external DTD"));
            return Err(Err::invalid("DOCTYPE", "no subset"));
        };
        let rn = core::str::from_utf8(&src[r0..r1]).map_err(|_| syn("UTF-8"))?;
        (&src[s..e], Some(rn))
    } else {
        (src, None)
    };
    let body = body.strip_prefix(&[0xEF, 0xBB, 0xBF]).unwrap_or(body);
    let bad = body.iter().any(|&b| b < 0x20 && !is_ws(b));
    ensure!(!bad, syn("illegal XML char"));
    ensure!(core::str::from_utf8(body).is_ok(), syn("invalid UTF-8"));
    let max_exp = body.len().saturating_mul(16).clamp(64 * 1024, 1024 * 1024);
    let mut d = Dtd {
        doc: SchemaDoc::new(Dia::XmlDtd),
        stack: body.iter().rev().copied().collect(),
        limits: (opts.max_depth, opts.max_nodes, max_exp),
        ..Dtd::default()
    };
    d.empty_sym = d.doc.intern("");
    d.pcdata_ty = d.doc.push_xsd_simple(Ty::STRING, Default::default())?;
    d.parse_all()?;
    ensure!(!d.elems.is_empty(), Err::invalid("DTD", "no <!ELEMENT>"));
    for n in &d.not_refs {
        ensure!(d.notations.contains(n), unres(n.into()));
    }
    for (name, &(_, cx, _)) in &d.elems {
        let i = cx.ok_or_else(|| unres(name.into()))?;
        if let Some(a) = d.attrs.remove(name) {
            d.doc.xsd_complex[i].attrs = a;
        }
    }
    d.doc.root = if let Some(w) = root_name {
        let r = d.elems.get(w).and_then(|s| s.1.map(|_| s.0));
        r.ok_or_else(|| Err::invalid(w, "DOCTYPE root undeclared"))?
    } else {
        let mut u: Vec<_> = d.elems.values().filter(|s| !s.2).map(|s| s.0).collect();
        if u.is_empty() {
            u = d.elems.values().map(|s| s.0).collect();
        }
        match u.as_slice() {
            &[one] => one,
            ids => d.doc.push_list_node(NodeKind::AnyOf, Ty::XML_ELEM, ids)?,
        }
    };
    d.doc.compile()?;
    Ok(d.doc)
}

/// Extracts and compiles the embedded `<!DOCTYPE root [...]>` internal DTD subset from `xml` and
/// validates the XML document against it with default options.
#[cfg(test)]
fn validate_xml_internal_dtd(xml: &[u8]) -> Res<ValidationReport> {
    validate_xml_internal_dtd_with_options(
        xml,
        &SchemaLoadOptions::default(),
        &ValidateOptions::default(),
    )
}

/// Extracts and compiles the embedded `<!DOCTYPE root [...]>` internal DTD subset from `xml` and
/// validates the XML document against it using the supplied load and validation limits.
pub fn validate_xml_internal_dtd_with_options(
    xml: &[u8],
    load_opts: &SchemaLoadOptions,
    validate_opts: &ValidateOptions,
) -> Res<ValidationReport> {
    validate_xml_internal_dtd_with_options_and_cancel(xml, load_opts, validate_opts, None)
}

/// Extracts and compiles the embedded `<!DOCTYPE root [...]>` internal DTD subset from `xml` and
/// validates the XML document against it using the supplied load limits, validation limits, and
/// cooperative cancellation token.
pub fn validate_xml_internal_dtd_with_options_and_cancel(
    xml: &[u8],
    load_opts: &SchemaLoadOptions,
    validate_opts: &ValidateOptions,
    cancel: Option<&dyn CancelToken>,
) -> Res<ValidationReport> {
    if cancel.is_some_and(CancelToken::is_cancelled) {
        return Ok(cancelled_report(ExecTier::Tier2TapeVec));
    }
    let Some((s, e, _, _, _)) = find_doctype_span(xml) else {
        return Err(Err::invalid("DOCTYPE", "no <!DOCTYPE> found"));
    };
    let doc = parse_dtd(&xml[s..e], load_opts)?;
    let mut sc = ValidateScratch::new();
    Ok(validate_xml_bytes_with_cancel(
        &doc,
        xml,
        validate_opts,
        &mut sc,
        cancel,
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ops::schema::{EmptyResolver, load_schema, validate_xml_bytes};

    fn validate_with(dtd: &[u8], xml: &[u8]) -> ValidationReport {
        let doc = parse_dtd(dtd, &SchemaLoadOptions::default()).expect("DTD should parse");
        assert_eq!(doc.dialect, Dia::XmlDtd);
        assert_eq!(doc.dialect.as_str(), "xml-dtd");
        let mut sc = ValidateScratch::new();
        validate_xml_bytes(&doc, xml, &ValidateOptions::default(), &mut sc)
    }

    #[test]
    fn dtd_empty_any_pcdata_and_mixed_models() {
        let dtd = br#"
            <!-- Core content model test -->
            <?target pi-data?>
            <!ELEMENT root (br, note, rich, bag)>
            <!ELEMENT br EMPTY>
            <!ELEMENT note (#PCDATA)>
            <!ELEMENT rich (#PCDATA | em | strong)*>
            <!ELEMENT em (#PCDATA)>
            <!ELEMENT strong (#PCDATA)>
            <!ELEMENT bag ANY>
        "#;
        let ok = validate_with(
            dtd,
            br#"<root><br/><note>hello</note><rich>hi <em>world</em> and <strong>rust</strong>!</rich><bag>free <x/> text</bag></root>"#,
        );
        assert!(ok.valid, "expected valid XML, got {:?}", ok.details);
        assert!(!validate_with(dtd, br#"<root><br>nope</br><note/><rich/><bag/></root>"#).valid);
        assert!(!validate_with(dtd, br#"<root><br/><note><em/></note><rich/><bag/></root>"#).valid);
        assert!(!validate_with(dtd, br#"<root><br/><note/><rich><br/></rich><bag/></root>"#).valid);
    }

    #[test]
    fn dtd_nested_sequence_choice_and_quantifiers() {
        let dtd = br#"
            <!ELEMENT root (a, (b | c)+, d?)>
            <!ELEMENT a EMPTY>
            <!ELEMENT b EMPTY>
            <!ELEMENT c EMPTY>
            <!ELEMENT d EMPTY>
        "#;
        assert!(validate_with(dtd, br#"<root><a/><b/></root>"#).valid);
        assert!(validate_with(dtd, br#"<root><a/><c/><b/><c/><d/></root>"#).valid);
        assert!(!validate_with(dtd, br#"<root><a/><d/></root>"#).valid);
        assert!(!validate_with(dtd, br#"<root><a/><b/><d/><d/></root>"#).valid);
        assert!(!validate_with(dtd, br#"<root><b/><a/></root>"#).valid);
        assert!(!validate_with(dtd, br#"<root><a/><b/><z/></root>"#).valid);
        assert!(!validate_with(dtd, br#"<root><a/>oops<b/></root>"#).valid);
    }

    #[test]
    fn dtd_attlist_required_fixed_enum_nmtoken_id_and_merges() {
        let dtd = br#"
            <!NOTATION png SYSTEM "image/png">
            <!NOTATION svg PUBLIC "-//W3C//DTD SVG//EN">
            <!ELEMENT widget (#PCDATA)>
            <!ATTLIST widget
                id ID #REQUIRED
                ref IDREF #IMPLIED
                refs IDREFS #IMPLIED
                mode (on | off) "on"
                ver CDATA #FIXED "2.0"
                tok NMTOKEN #IMPLIED
                toks NMTOKENS #IMPLIED
                fmt NOTATION (png | svg) #IMPLIED>
            <!ATTLIST widget
                mode (ignored | second) #REQUIRED
                extra CDATA #IMPLIED>
        "#;
        let ok = validate_with(
            dtd,
            br#"<widget id="w1" ref="w1" refs="a b" mode="off" ver="2.0" tok="v-1.2" toks="1 2_a" fmt="png" extra="ok">hi</widget>"#,
        );
        assert!(ok.valid, "expected valid attrs, got {:?}", ok.details);

        let missing_req = validate_with(dtd, br#"<widget mode="on"/>"#);
        assert!(!missing_req.valid);
        assert!(
            missing_req
                .details
                .iter()
                .any(|d| d.rule_id == "xsd-attr-required")
        );

        let bad_fixed = validate_with(dtd, br#"<widget id="w1" ver="1.0"/>"#);
        assert!(!bad_fixed.valid);
        assert!(
            bad_fixed
                .details
                .iter()
                .any(|d| d.rule_id == "xsd-attr-fixed")
        );

        assert!(!validate_with(dtd, br#"<widget id="w1" mode="ignored"/>"#).valid);
        assert!(!validate_with(dtd, br#"<widget id="w1" tok="bad token"/>"#).valid);
        assert!(!validate_with(dtd, br#"<widget id="w1" tok="a@b"/>"#).valid);
        assert!(!validate_with(dtd, br#"<widget id="1invalid"/>"#).valid);
        assert!(!validate_with(dtd, br#"<widget id="w1" toks="   "/>"#).valid);
        assert!(!validate_with(dtd, br#"<widget id="w1" bogus="1"/>"#).valid);
    }

    #[test]
    fn dtd_embedded_internal_doctype_validation_and_extraction() {
        let xml_ok = br#"<?xml version="1.0" encoding="UTF-8"?>
            <!-- prolog comment -->
            <!DOCTYPE note [
                <!ELEMENT note (to, body)>
                <!ELEMENT to (#PCDATA)>
                <!ELEMENT body (#PCDATA)>
                <!ATTLIST note lang (en|fr) #REQUIRED>
            ]>
            <note lang="en"><to>Alice</to><body>Hello</body></note>"#;
        let sub = extract_internal_dtd_subset(xml_ok).expect("subset should extract");
        assert!(sub.starts_with(b"\n                <!ELEMENT note"));

        let rep = validate_xml_internal_dtd(xml_ok).expect("internal DTD should compile");
        assert!(rep.valid, "expected valid XML, got {:?}", rep.details);

        let tight = ValidateOptions::default().with_max_nodes(Some(2));
        let rep_lim =
            validate_xml_internal_dtd_with_options(xml_ok, &SchemaLoadOptions::default(), &tight)
                .expect("internal DTD should enforce max_nodes");
        assert!(!rep_lim.valid, "expected max_nodes failure on internal DTD");
        assert!(rep_lim.truncated, "expected truncated=true on internal DTD");
        assert_eq!(
            rep_lim.details.first().map(|d| d.rule_id),
            Some("max-nodes")
        );

        let xml_bad = br#"<!DOCTYPE note [
            <!ELEMENT note (to, body)>
            <!ELEMENT to (#PCDATA)>
            <!ELEMENT body (#PCDATA)>
        ]><note><body>wrong order</body><to>Alice</to></note>"#;
        assert!(!validate_xml_internal_dtd(xml_bad).unwrap().valid);

        let xml_wrong_root = br#"<!DOCTYPE note [
            <!ELEMENT note (to)>
            <!ELEMENT to (#PCDATA)>
        ]><to>wrong root</to>"#;
        assert!(!validate_xml_internal_dtd(xml_wrong_root).unwrap().valid);

        let doc = load_schema(
            sub,
            Dia::XmlDtd,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .expect("load_schema should support XmlDtd");
        assert_eq!(doc.dialect, Dia::XmlDtd);
    }

    #[test]
    fn dtd_entities_notations_pe_expansion_and_anti_dos() {
        let safe_pe = br#"
            <!NOTATION gif SYSTEM "image/gif">
            <!ENTITY logo SYSTEM "logo.gif" NDATA gif>
            <!ENTITY % inline "(a | b)+">
            <!ELEMENT doc %inline;>
            <!ELEMENT a EMPTY>
            <!ELEMENT b EMPTY>
        "#;
        assert!(validate_with(safe_pe, br#"<doc><a/><b/></doc>"#).valid);

        let ext_pe = br#"<!ENTITY % evil SYSTEM "http://evil.example/x.dtd"><!ELEMENT a EMPTY>"#;
        assert!(matches!(
            parse_dtd(ext_pe, &SchemaLoadOptions::default()),
            Err(Err::UnsupportedDialectFeature {
                dialect: Dia::XmlDtd,
                feature: "external-entity",
                ..
            })
        ));
        let ext_ge = br#"<!ENTITY xxe SYSTEM "file:///etc/passwd"><!ELEMENT a EMPTY>"#;
        assert!(matches!(
            parse_dtd(ext_ge, &SchemaLoadOptions::default()),
            Err(Err::UnsupportedDialectFeature {
                dialect: Dia::XmlDtd,
                feature: "external-entity",
                ..
            })
        ));

        let mut bomb = String::from(r#"<!ENTITY % e0 "aaaaaaaaaa">"#);
        for i in 1..12 {
            bomb.push_str(&format!(
                "<!ENTITY % e{i} \"%e{p};%e{p};%e{p};%e{p};%e{p};%e{p};%e{p};%e{p};%e{p};%e{p};\">",
                p = i - 1
            ));
        }
        bomb.push_str("<!ELEMENT a EMPTY>");
        assert!(matches!(
            parse_dtd(bomb.as_bytes(), &SchemaLoadOptions::default()),
            Err(Err::LimitExceeded { .. })
        ));

        let deep = format!("<!ELEMENT a {}a{}>", "(".repeat(80), ")".repeat(80));
        let opts = SchemaLoadOptions {
            max_depth: 32,
            ..SchemaLoadOptions::default()
        };
        assert!(matches!(
            parse_dtd(deep.as_bytes(), &opts),
            Err(Err::LimitExceeded { .. })
        ));

        let mut wide = String::from("<!ELEMENT r (");
        for i in 0..380 {
            if i > 0 {
                wide.push(',');
            }
            wide.push_str(&format!("e{i}?"));
        }
        wide.push_str(")>");
        for i in 0..380 {
            wide.push_str(&format!("<!ELEMENT e{i} EMPTY>"));
        }
        assert!(matches!(
            parse_dtd(wide.as_bytes(), &SchemaLoadOptions::default()),
            Err(Err::LimitExceeded { .. })
        ));

        for bad in [
            &b""[..],
            b"<!ELEMENT a (b, c | d)><!ELEMENT b EMPTY><!ELEMENT c EMPTY><!ELEMENT d EMPTY>",
            b"<!ELEMENT a (#PCDATA | b)><!ELEMENT b EMPTY>",
            b"<!ELEMENT a (b)**><!ELEMENT b EMPTY>",
            b"<!ELEMENT a ()>",
            b"<!ELEMENT a EMPTY><!ATTLIST a id ID #FIXED \"x\">",
            b"<!ELEMENT a (missing)>",
            b"<!-- bad -- comment --><!ELEMENT a EMPTY>",
            b"<!ELEMENT a EMPTY",
        ] {
            assert!(
                parse_dtd(bad, &SchemaLoadOptions::default()).is_err(),
                "expected error for malformed DTD: {:?}",
                core::str::from_utf8(bad)
            );
        }
    }

    #[test]
    fn dtd_recursive_element_model() {
        let dtd = br#"
            <!ELEMENT node (node*)>
            <!ATTLIST node name NMTOKEN #REQUIRED>
        "#;
        assert!(
            validate_with(
                dtd,
                br#"<node name="root"><node name="c1"/><node name="c2"><node name="gc"/></node></node>"#,
            )
            .valid
        );
        assert!(!validate_with(dtd, br#"<node name="root"><other/></node>"#).valid);
    }

    #[test]
    fn internal_dtd_respects_cancel_token() {
        use core::sync::atomic::{AtomicUsize, Ordering};

        struct CancelAfter {
            left: AtomicUsize,
        }
        impl CancelToken for CancelAfter {
            fn is_cancelled(&self) -> bool {
                #[allow(deprecated)] // MSRV 1.89: AtomicUsize::try_update was added after 1.89
                self.left
                    .fetch_update(Ordering::AcqRel, Ordering::Acquire, |n| n.checked_sub(1))
                    .is_err()
            }
        }

        let xml = br#"<!DOCTYPE root [
            <!ELEMENT root (item+)>
            <!ELEMENT item (#PCDATA)>
        ]><root><item>a</item><item>b</item><item>c</item></root>"#;

        // Pre-cancelled token returns a cancelled report immediately (even before DOCTYPE scan).
        let pre = CancelAfter {
            left: AtomicUsize::new(0),
        };
        let rep_pre = validate_xml_internal_dtd_with_options_and_cancel(
            b"<not-a-doctype/>",
            &SchemaLoadOptions::default(),
            &ValidateOptions::default(),
            Some(&pre),
        )
        .expect("pre-cancelled should return Ok(cancelled report)");
        assert!(!rep_pre.valid && rep_pre.truncated && rep_pre.cancelled);

        // Delayed cancellation trips inside XML validation after DTD compilation succeeds.
        let mid = CancelAfter {
            left: AtomicUsize::new(2),
        };
        let rep_mid = validate_xml_internal_dtd_with_options_and_cancel(
            xml,
            &SchemaLoadOptions::default(),
            &ValidateOptions::default(),
            Some(&mid),
        )
        .expect("mid-validation cancel should return Ok(cancelled report)");
        assert!(!rep_mid.valid && rep_mid.truncated && rep_mid.cancelled);

        // Passing `None` validates normally.
        let rep_ok = validate_xml_internal_dtd_with_options_and_cancel(
            xml,
            &SchemaLoadOptions::default(),
            &ValidateOptions::default(),
            None,
        )
        .expect("uncancelled internal DTD should succeed");
        assert!(rep_ok.valid && !rep_ok.cancelled && !rep_ok.truncated);
    }
}
