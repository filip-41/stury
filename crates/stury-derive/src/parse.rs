//! Minimal zero-dependency `proc_macro::TokenStream` parser for structs, enums, generics, and
//! `#[stury(...)]` attributes.

use proc_macro::{Delimiter, Span, TokenStream, TokenTree};

pub(crate) struct Error {
    pub(crate) span: Span,
    pub(crate) msg: String,
}
impl Error {
    pub(crate) fn new(span: Span, msg: impl Into<String>) -> Self {
        Self {
            span,
            msg: msg.into(),
        }
    }
}
macro_rules! bail { ($sp:expr, $($a:tt)*) => { return Err(Error::new($sp, format!($($a)*))) }; }

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum RenameRule {
    Camel,
    Snake,
    Kebab,
    Pascal,
    ScreamingSnake,
}
impl RenameRule {
    fn parse(s: &str, sp: Span) -> Result<Self, Error> {
        Ok(match s {
            "camelCase" => Self::Camel,
            "snake_case" => Self::Snake,
            "kebab-case" => Self::Kebab,
            "PascalCase" => Self::Pascal,
            "SCREAMING_SNAKE_CASE" => Self::ScreamingSnake,
            _ => bail!(sp, "unsupported rename_all `{s}`"),
        })
    }
    fn apply(self, raw: &str) -> String {
        let (mut out, mut first) = (String::with_capacity(raw.len() + 4), true);
        let mut push = |w: &str| {
            if !first {
                match self {
                    Self::Snake | Self::ScreamingSnake => out.push('_'),
                    Self::Kebab => out.push('-'),
                    _ => {}
                }
            }
            let mut it = w.chars();
            match self {
                Self::Snake | Self::Kebab => it.for_each(|c| out.extend(c.to_lowercase())),
                Self::ScreamingSnake => it.for_each(|c| out.extend(c.to_uppercase())),
                Self::Camel if first => it.for_each(|c| out.extend(c.to_lowercase())),
                Self::Pascal | Self::Camel => {
                    if let Some(f) = it.next() {
                        out.extend(f.to_uppercase());
                        it.for_each(|c| out.extend(c.to_lowercase()));
                    }
                }
            }
            first = false;
        };
        for seg in raw.split('_').filter(|s| !s.is_empty()) {
            let (mut st, mut prev, mut it) = (0usize, None::<char>, seg.char_indices().peekable());
            while let Some((i, c)) = it.next() {
                let n = it.peek().map(|&(_, nc)| nc);
                let up_lo = |p: char| p.is_uppercase() && n.is_some_and(char::is_lowercase);
                if c.is_uppercase()
                    && prev.is_some_and(|p| p.is_lowercase() || p.is_ascii_digit() || up_lo(p))
                {
                    push(&seg[st..i]);
                    st = i;
                }
                prev = Some(c);
            }
            push(&seg[st..]);
        }
        if first { raw.to_owned() } else { out }
    }
}

pub(crate) enum EnumTagging {
    External,
    Internal { tag: String },
    Adjacent { tag: String, content: String },
    Untagged,
}
#[derive(PartialEq, Eq)]
pub(crate) enum DefaultSpec {
    None,
    Default,
    FnPath(String),
}
#[derive(PartialEq, Eq)]
pub(crate) enum ParamKind {
    Lifetime,
    Type,
    Const,
}
pub(crate) struct GenericParam {
    pub(crate) kind: ParamKind,
    pub(crate) name: String,
    pub(crate) decl: String,
}
#[derive(Default)]
pub(crate) struct Generics {
    pub(crate) params: Vec<GenericParam>,
    pub(crate) where_preds: Vec<String>,
}
#[derive(Default)]
pub(crate) struct ModelConstraints {
    pub(crate) min_length: Option<usize>,
    pub(crate) max_length: Option<usize>,
    pub(crate) minimum: Option<f64>,
    pub(crate) maximum: Option<f64>,
    pub(crate) exclusive_minimum: Option<f64>,
    pub(crate) exclusive_maximum: Option<f64>,
    pub(crate) multiple_of: Option<f64>,
    pub(crate) min_items: Option<usize>,
    pub(crate) max_items: Option<usize>,
    pub(crate) pattern: Option<String>,
    pub(crate) format: Option<String>,
    pub(crate) redact: bool,
    pub(crate) nested: bool,
}
pub(crate) struct Field {
    pub(crate) ident: Option<String>,
    pub(crate) ty: String,
    pub(crate) wire_name: String,
    pub(crate) default: DefaultSpec,
    pub(crate) skip: bool,
    pub(crate) skip_if: Option<String>,
    pub(crate) flatten: bool,
    pub(crate) constraints: ModelConstraints,
}
pub(crate) enum Fields {
    Unit,
    Tuple(Vec<Field>),
    Named(Vec<Field>),
}
pub(crate) struct Variant {
    pub(crate) ident: String,
    pub(crate) wire_name: String,
    pub(crate) skip: bool,
    pub(crate) fields: Fields,
}
pub(crate) enum ItemBody {
    Struct(Fields),
    Enum(Vec<Variant>),
}
pub(crate) struct DeriveItem {
    pub(crate) ident: String,
    pub(crate) crate_path: Option<String>,
    pub(crate) deny_unknown: bool,
    pub(crate) container_default: bool,
    pub(crate) after: Vec<String>,
    pub(crate) tagging: EnumTagging,
    pub(crate) generics: Generics,
    pub(crate) borrowed_lifetimes: Vec<String>,
    pub(crate) body: ItemBody,
}

fn wire_name(ident: &str, ren: Option<&str>, rule: Option<RenameRule>) -> String {
    ren.map(str::to_owned).unwrap_or_else(|| {
        let b = ident.strip_prefix("r#").unwrap_or(ident);
        rule.map_or_else(|| b.to_owned(), |r| r.apply(b))
    })
}
fn is_p(t: &TokenTree, ch: char) -> bool {
    matches!(t, TokenTree::Punct(p) if p.as_char() == ch)
}
fn is_g(t: Option<&TokenTree>, d: Delimiter) -> bool {
    matches!(t, Some(TokenTree::Group(g)) if g.delimiter() == d)
}
fn toks_str(toks: &[TokenTree]) -> String {
    toks.iter().cloned().collect::<TokenStream>().to_string()
}
fn check_path(p: &str, sp: Span) -> Result<(), Error> {
    if p.trim().is_empty() || p.parse::<TokenStream>().is_err() {
        bail!(sp, "invalid Rust path `{p}`");
    }
    Ok(())
}
fn push_uniq(dst: &mut Vec<String>, src: impl IntoIterator<Item = String>) {
    for s in src {
        if !dst.contains(&s) {
            dst.push(s);
        }
    }
}
fn step_angle(tok: &TokenTree, a: &mut usize, d: &mut bool) {
    match tok {
        TokenTree::Punct(p) if p.as_char() == '<' => {
            *a += 1;
            *d = false;
        }
        TokenTree::Punct(p) if p.as_char() == '>' && !*d => {
            *a = a.saturating_sub(1);
            *d = false;
        }
        TokenTree::Punct(p) => *d = p.as_char() == '-',
        _ => *d = false,
    }
}

struct Cursor {
    toks: Vec<TokenTree>,
    pos: usize,
}
impl Cursor {
    fn new(ts: TokenStream) -> Self {
        Self {
            toks: ts.into_iter().collect(),
            pos: 0,
        }
    }
    fn peek(&self) -> Option<&TokenTree> {
        self.toks.get(self.pos)
    }
    fn span(&self) -> Span {
        self.peek()
            .or_else(|| self.toks.last())
            .map_or_else(Span::call_site, TokenTree::span)
    }
    fn is_id(&self, kw: &str) -> bool {
        matches!(self.peek(), Some(TokenTree::Ident(id)) if id.to_string() == kw)
    }
    fn next(&mut self) -> Option<TokenTree> {
        let t = self.toks.get(self.pos)?.clone();
        self.pos += 1;
        Some(t)
    }
    fn eat(&mut self, ch: char) -> bool {
        let ok = self.peek().is_some_and(|t| is_p(t, ch));
        self.pos += usize::from(ok);
        ok
    }
    fn ident(&mut self, want: &str) -> Result<(String, Span), Error> {
        match self.next() {
            Some(TokenTree::Ident(id)) => Ok((id.to_string(), id.span())),
            o => bail!(
                o.map_or_else(|| self.span(), |t| t.span()),
                "expected {want}"
            ),
        }
    }
    fn group(&mut self, d: Delimiter, want: &str) -> Result<(TokenStream, Span), Error> {
        match self.next() {
            Some(TokenTree::Group(g)) if g.delimiter() == d => Ok((g.stream(), g.span())),
            o => bail!(
                o.map_or_else(|| self.span(), |t| t.span()),
                "expected {want}"
            ),
        }
    }
    fn skip_vis(&mut self) {
        if self.is_id("pub") {
            self.next();
            if is_g(self.peek(), Delimiter::Parenthesis) {
                self.next();
            }
        }
    }
    fn take_bal(
        &mut self,
        angle: bool,
        eat: bool,
        mut stop: impl FnMut(&TokenTree) -> bool,
    ) -> Vec<TokenTree> {
        let (mut out, mut a, mut d) = (Vec::new(), 0usize, false);
        while let Some(t) = self.peek() {
            if a == 0 && stop(t) {
                if eat {
                    self.next();
                }
                break;
            }
            let tok = self.next().unwrap();
            if angle {
                step_angle(&tok, &mut a, &mut d);
            }
            out.push(tok);
        }
        out
    }
}

struct Meta {
    key: String,
    sp: Span,
    val: Option<(String, bool, Span)>,
}
impl Meta {
    fn req_str(&self) -> Result<(&str, Span), Error> {
        match &self.val {
            Some((s, false, sp)) => Ok((s.as_str(), *sp)),
            Some((_, true, sp)) => bail!(*sp, "`#[stury({})]` requires a string literal", self.key),
            None => bail!(self.sp, "`#[stury({})]` requires `= \"...\"`", self.key),
        }
    }
    fn req_num<T: core::str::FromStr>(&self, ok: fn(&T) -> bool, kind: &str) -> Result<T, Error> {
        let Some((raw, true, sp)) = &self.val else {
            bail!(self.sp, "`#[stury({})]` requires {kind}", self.key);
        };
        raw.replace('_', "")
            .parse::<T>()
            .ok()
            .filter(ok)
            .ok_or_else(|| Error::new(*sp, format!("invalid {kind} `{raw}` for `{}`", self.key)))
    }
    fn req_flag(&self) -> Result<(), Error> {
        if let Some((_, _, sp)) = &self.val {
            bail!(*sp, "`#[stury({})]` takes no value", self.key);
        }
        Ok(())
    }
}

/// Parses a `struct` or `enum` derive input into a validated [`DeriveItem`].
pub(crate) fn parse_item(input: TokenStream) -> Result<DeriveItem, Error> {
    let mut cur = Cursor::new(input);
    let raw_attrs = parse_stury_attrs(&mut cur)?;
    cur.skip_vis();
    let (kw, sp) = cur.ident("`struct` or `enum`")?;
    let is_enum = match kw.as_str() {
        "enum" => true,
        "struct" => false,
        "union" => bail!(sp, "SturyDecode/SturyEncode cannot be derived for unions"),
        _ => bail!(sp, "expected `struct` or `enum`, found `{kw}`"),
    };
    let (ra, deny_unknown, container_default, crate_path, after, tagging) =
        parse_container_attrs(&raw_attrs, is_enum)?;
    let (ident, _) = cur.ident("item identifier")?;
    let mut generics = if cur.eat('<') {
        parse_generics(&mut cur, sp)?
    } else {
        Generics::default()
    };
    if cur.is_id("where") {
        generics.where_preds = parse_where(&mut cur, false);
    }
    let decl_lts: Vec<String> = generics
        .params
        .iter()
        .filter(|p| p.kind == ParamKind::Lifetime)
        .map(|p| p.name.clone())
        .collect();
    let mut borrowed_lifetimes = Vec::new();
    let body = if is_enum {
        let ts = cur.group(Delimiter::Brace, "enum body")?.0;
        ItemBody::Enum(parse_variants(
            ts,
            ra,
            &tagging,
            &decl_lts,
            &mut borrowed_lifetimes,
        )?)
    } else if is_g(cur.peek(), Delimiter::Brace) {
        let ts = cur.group(Delimiter::Brace, "struct body")?.0;
        ItemBody::Struct(Fields::Named(parse_fields(
            ts,
            true,
            ra,
            &decl_lts,
            &mut borrowed_lifetimes,
        )?))
    } else if is_g(cur.peek(), Delimiter::Parenthesis) {
        let (ts, gsp) = cur.group(Delimiter::Parenthesis, "tuple body")?;
        if cur.is_id("where") {
            generics.where_preds = parse_where(&mut cur, true);
        }
        if deny_unknown {
            bail!(gsp, "`deny_unknown_fields` invalid on tuple structs");
        }
        ItemBody::Struct(Fields::Tuple(parse_fields(
            ts,
            false,
            None,
            &decl_lts,
            &mut borrowed_lifetimes,
        )?))
    } else if cur.eat(';') {
        ItemBody::Struct(Fields::Unit)
    } else {
        bail!(
            cur.span(),
            "expected struct body `{{ ... }}`, `( ... )`, or `;`"
        );
    };
    Ok(DeriveItem {
        ident,
        crate_path,
        deny_unknown,
        container_default,
        after,
        tagging,
        generics,
        borrowed_lifetimes,
        body,
    })
}

fn parse_stury_attrs(cur: &mut Cursor) -> Result<Vec<Meta>, Error> {
    let mut out = Vec::new();
    while cur.eat('#') {
        cur.eat('!');
        let (ts, sp) = cur.group(Delimiter::Bracket, "`[...]` attribute")?;
        let mut ic = Cursor::new(ts);
        if !ic.is_id("stury") {
            continue;
        }
        ic.next();
        let (args, asp) = ic.group(Delimiter::Parenthesis, "`#[stury(...)]`")?;
        if ic.peek().is_some() {
            bail!(asp, "unexpected tokens in `#[stury(...)]`");
        }
        let mut ac = Cursor::new(args);
        while ac.peek().is_some() {
            let (key, ksp) = ac.ident("attribute key")?;
            let val = if ac.eat('=') {
                let neg = ac.eat('-');
                let Some(TokenTree::Literal(lit)) = ac.next() else {
                    bail!(ksp, "expected literal for `{key}`")
                };
                let (raw, sp) = (lit.to_string(), lit.span());
                let is_num = raw.bytes().next().is_some_and(|b| b.is_ascii_digit());
                Some(if neg && is_num {
                    (format!("-{raw}"), true, sp)
                } else if !neg && (raw.starts_with('"') || raw.starts_with('r')) {
                    (parse_str_lit(&raw, sp)?, false, sp)
                } else if !neg && is_num {
                    (raw, true, sp)
                } else {
                    bail!(sp, "expected string or numeric literal for `{key}`")
                })
            } else {
                None
            };
            out.push(Meta { key, sp: ksp, val });
            if ac.peek().is_some() && !ac.eat(',') {
                bail!(sp, "expected `,` between `#[stury(...)]` items");
            }
        }
    }
    Ok(out)
}

fn parse_str_lit(raw: &str, sp: Span) -> Result<String, Error> {
    if let Some(rest) = raw.strip_prefix('r') {
        let n = rest.bytes().take_while(|&b| b == b'#').count();
        return rest[n..]
            .strip_prefix('"')
            .and_then(|s| s.strip_suffix(&format!("\"{}", "#".repeat(n))))
            .map(str::to_owned)
            .ok_or_else(|| Error::new(sp, "expected string literal"));
    }
    let inner = raw
        .strip_prefix('"')
        .and_then(|s| s.strip_suffix('"'))
        .ok_or_else(|| Error::new(sp, "expected string literal"))?;
    let (mut out, mut it) = (String::with_capacity(inner.len()), inner.chars().peekable());
    while let Some(c) = it.next() {
        if c != '\\' {
            out.push(c);
            continue;
        }
        match it.next() {
            Some(x @ ('"' | '\'' | '\\')) => out.push(x),
            Some('n') => out.push('\n'),
            Some('r') => out.push('\r'),
            Some('t') => out.push('\t'),
            Some('0') => out.push('\0'),
            Some('\n' | '\r') => {
                while it
                    .peek()
                    .is_some_and(|c| matches!(c, ' ' | '\t' | '\n' | '\r'))
                {
                    it.next();
                }
            }
            Some('x') => {
                let h: String = it.by_ref().take(2).collect();
                let b = u8::from_str_radix(&h, 16)
                    .ok()
                    .filter(|&v| v <= 0x7F)
                    .ok_or_else(|| Error::new(sp, "invalid \\xNN escape"))?;
                out.push(b as char);
            }
            Some('u') if it.next() == Some('{') => {
                let h: String = it
                    .by_ref()
                    .take_while(|&x| x != '}')
                    .filter(|&x| x != '_')
                    .collect();
                out.push(
                    u32::from_str_radix(&h, 16)
                        .ok()
                        .and_then(char::from_u32)
                        .ok_or_else(|| Error::new(sp, "invalid \\u{...} escape"))?,
                );
            }
            _ => bail!(sp, "unsupported escape in string literal"),
        }
    }
    Ok(out)
}

type CAttrs = (
    Option<RenameRule>,
    bool,
    bool,
    Option<String>,
    Vec<String>,
    EnumTagging,
);
fn parse_container_attrs(items: &[Meta], is_enum: bool) -> Result<CAttrs, Error> {
    let (mut ra, mut deny, mut def, mut cpath, mut after, mut tag, mut content, mut untag) =
        (None, false, false, None, Vec::new(), None, None, None);
    for m in items {
        match m.key.as_str() {
            "rename_all" => {
                let (v, sp) = m.req_str()?;
                ra = Some(RenameRule::parse(v, sp)?);
            }
            "deny_unknown_fields" => {
                m.req_flag()?;
                deny = true;
            }
            "default" => {
                m.req_flag()?;
                def = true;
            }
            "crate" => {
                let (v, sp) = m.req_str()?;
                check_path(v, sp)?;
                cpath = Some(v.to_owned());
            }
            "after" => {
                let (v, sp) = m.req_str()?;
                check_path(v, sp)?;
                after.push(v.to_owned());
            }
            "tag" => {
                let (v, sp) = m.req_str()?;
                tag = Some((v.to_owned(), sp));
            }
            "content" => {
                let (v, sp) = m.req_str()?;
                content = Some((v.to_owned(), sp));
            }
            "untagged" => {
                m.req_flag()?;
                untag = Some(m.sp);
            }
            o => bail!(m.sp, "unknown container attribute `{o}`"),
        }
    }
    if !is_enum && let Some(sp) = tag.as_ref().or(content.as_ref()).map(|x| x.1).or(untag) {
        bail!(sp, "`tag`/`content`/`untagged` only valid on enums");
    }
    let tagging = match (tag, content, untag) {
        (None, None, None) => EnumTagging::External,
        (None, None, Some(_)) => EnumTagging::Untagged,
        (Some((t, _)), None, None) => EnumTagging::Internal { tag: t },
        (Some((t, _)), Some((c, _)), None) => EnumTagging::Adjacent { tag: t, content: c },
        (None, Some((_, sp)), _) => bail!(sp, "`content` requires `tag`"),
        (_, _, Some(sp)) => bail!(sp, "`untagged` conflicts with `tag`/`content`"),
    };
    Ok((ra, deny, def, cpath, after, tagging))
}

fn split_commas(toks: &[TokenTree]) -> Vec<&[TokenTree]> {
    let (mut out, mut st, mut a, mut d) = (Vec::new(), 0, 0, false);
    for (i, t) in toks.iter().enumerate() {
        if a == 0 && is_p(t, ',') {
            out.push(&toks[st..i]);
            st = i + 1;
            d = false;
        } else {
            step_angle(t, &mut a, &mut d);
        }
    }
    if st < toks.len() {
        out.push(&toks[st..]);
    }
    out
}

fn parse_generics(cur: &mut Cursor, sp: Span) -> Result<Generics, Error> {
    let inner = cur.take_bal(true, true, |t| is_p(t, '>'));
    if !cur
        .toks
        .get(cur.pos.saturating_sub(1))
        .is_some_and(|t| is_p(t, '>'))
    {
        bail!(sp, "unclosed `<` in generics");
    }
    let mut params = Vec::new();
    for chunk in split_commas(&inner) {
        let mut i = 0;
        while i + 1 < chunk.len() && is_p(&chunk[i], '#') {
            i += 2;
        }
        let s = &chunk[i..];
        if s.is_empty() {
            continue;
        }
        let (mut a, mut d, mut eq) = (0, false, s.len());
        for (j, t) in s.iter().enumerate() {
            if a == 0 && is_p(t, '=') {
                eq = j;
                break;
            }
            step_angle(t, &mut a, &mut d);
        }
        let (kind, name) = match (&s[0], s.get(1)) {
            (t, Some(TokenTree::Ident(id))) if is_p(t, '\'') => {
                (ParamKind::Lifetime, format!("'{id}"))
            }
            (TokenTree::Ident(k), Some(TokenTree::Ident(c))) if k.to_string() == "const" => {
                (ParamKind::Const, c.to_string())
            }
            (TokenTree::Ident(id), _) => (ParamKind::Type, id.to_string()),
            (o, _) => bail!(o.span(), "unexpected generic parameter"),
        };
        params.push(GenericParam {
            kind,
            name,
            decl: toks_str(&s[..eq]),
        });
    }
    Ok(Generics {
        params,
        where_preds: Vec::new(),
    })
}

fn parse_where(cur: &mut Cursor, semi_only: bool) -> Vec<String> {
    cur.next();
    let toks = cur.take_bal(true, false, |t| {
        is_p(t, ';') || (!semi_only && is_g(Some(t), Delimiter::Brace))
    });
    split_commas(&toks)
        .into_iter()
        .map(toks_str)
        .filter(|s| !s.trim().is_empty())
        .collect()
}

fn collect_lts_iter(
    iter: impl IntoIterator<Item = TokenTree>,
    decl: &[String],
    out: &mut Vec<String>,
) {
    let mut it = iter.into_iter().peekable();
    while let Some(tok) = it.next() {
        match tok {
            t if is_p(&t, '\'') => {
                if let Some(TokenTree::Ident(id)) = it.peek() {
                    let s = format!("'{id}");
                    if decl.contains(&s) && !out.contains(&s) {
                        out.push(s);
                    }
                    it.next();
                }
            }
            TokenTree::Group(g) => collect_lts_iter(g.stream(), decl, out),
            _ => {}
        }
    }
}

fn collect_lts(toks: &[TokenTree], decl: &[String], out: &mut Vec<String>) {
    collect_lts_iter(toks.iter().cloned(), decl, out);
}

fn check_borrows(
    ty_toks: &[TokenTree],
    borrow: Option<(Option<(String, Span)>, Span)>,
    skip: bool,
    decl: &[String],
    out: &mut Vec<String>,
) -> Result<(), Error> {
    let mut add = Vec::new();
    match borrow {
        Some((Some((v, sp)), _)) => {
            for p in v.split('+').map(str::trim).filter(|s| !s.is_empty()) {
                let ok = p.strip_prefix('\'').is_some_and(|r| {
                    !r.is_empty() && r.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')
                });
                if !ok {
                    bail!(sp, "invalid lifetime `{p}` in `#[stury(borrow)]`");
                }
                if !decl.iter().any(|x| x == p) {
                    bail!(sp, "unknown lifetime `{p}` in `#[stury(borrow)]`");
                }
                add.push(p.to_owned());
            }
            if add.is_empty() {
                bail!(sp, "`#[stury(borrow = ...)]` requires a lifetime");
            }
        }
        Some((None, sp)) => {
            collect_lts(ty_toks, decl, &mut add);
            if add.is_empty() {
                bail!(sp, "`#[stury(borrow)]` requires a lifetime on the field");
            }
        }
        None if !skip => {
            let is_pd = ty_toks
                .iter()
                .take_while(|t| !is_p(t, '<'))
                .last()
                .is_some_and(|t| t.to_string() == "PhantomData");
            if !is_pd {
                collect_lts(ty_toks, decl, &mut add);
            }
        }
        None => {}
    }
    if !skip {
        push_uniq(out, add);
    }
    Ok(())
}

fn parse_fields(
    ts: TokenStream,
    named: bool,
    rule: Option<RenameRule>,
    decl: &[String],
    borrowed: &mut Vec<String>,
) -> Result<Vec<Field>, Error> {
    let (mut cur, mut out) = (Cursor::new(ts), Vec::new());
    while cur.peek().is_some() {
        let raw = parse_stury_attrs(&mut cur)?;
        if cur.peek().is_none() {
            break;
        }
        cur.skip_vis();
        let ident = if named {
            let (id, _) = cur.ident("field name")?;
            if !cur.eat(':') {
                bail!(cur.span(), "expected `:`");
            }
            Some(id)
        } else {
            None
        };
        let ty_toks = cur.take_bal(true, true, |t| is_p(t, ','));
        let (mut ren, mut def, mut skip, mut skip_if, mut flat, mut bor, mut fsp, mut c) = (
            None,
            DefaultSpec::None,
            false,
            None,
            false,
            None,
            None,
            ModelConstraints::default(),
        );
        for m in &raw {
            match m.key.as_str() {
                "rename" => ren = Some(m.req_str()?.0.to_owned()),
                "default" => {
                    def = match &m.val {
                        None => DefaultSpec::Default,
                        Some((v, false, sp)) => {
                            check_path(v, *sp)?;
                            DefaultSpec::FnPath(v.clone())
                        }
                        Some((_, true, sp)) => {
                            bail!(*sp, "`#[stury(default = ...)]` requires string")
                        }
                    }
                }
                "skip" => {
                    m.req_flag()?;
                    skip = true;
                }
                "skip_serializing_if" => {
                    let (v, sp) = m.req_str()?;
                    check_path(v, sp)?;
                    skip_if = Some(v.to_owned());
                }
                "flatten" => {
                    m.req_flag()?;
                    if !named {
                        bail!(m.sp, "`flatten` only valid on named fields");
                    }
                    flat = true;
                    fsp = Some(m.sp);
                }
                "borrow" => {
                    let bv = match &m.val {
                        None => None,
                        Some((s, false, sp)) => Some((s.clone(), *sp)),
                        Some((_, true, sp)) => {
                            bail!(*sp, "`#[stury(borrow = ...)]` requires string")
                        }
                    };
                    bor = Some((bv, m.sp));
                }
                "min_length" => c.min_length = Some(m.req_num(|_| true, "usize")?),
                "max_length" => c.max_length = Some(m.req_num(|_| true, "usize")?),
                "minimum" => c.minimum = Some(m.req_num(|v: &f64| v.is_finite(), "number")?),
                "maximum" => c.maximum = Some(m.req_num(|v: &f64| v.is_finite(), "number")?),
                "exclusive_minimum" => {
                    c.exclusive_minimum = Some(m.req_num(|v: &f64| v.is_finite(), "number")?)
                }
                "exclusive_maximum" => {
                    c.exclusive_maximum = Some(m.req_num(|v: &f64| v.is_finite(), "number")?)
                }
                "multiple_of" => {
                    c.multiple_of = Some(m.req_num(|v: &f64| v.is_finite(), "number")?)
                }
                "min_items" => c.min_items = Some(m.req_num(|_| true, "usize")?),
                "max_items" => c.max_items = Some(m.req_num(|_| true, "usize")?),
                "pattern" => c.pattern = Some(m.req_str()?.0.to_owned()),
                "format" => {
                    let (f, sp) = m.req_str()?;
                    if !matches!(
                        f,
                        "email"
                            | "uri"
                            | "uuid"
                            | "ipv4"
                            | "ipv6"
                            | "date"
                            | "date-time"
                            | "hostname"
                    ) {
                        bail!(sp, "unsupported `#[stury(format = \"{f}\")]`");
                    }
                    c.format = Some(f.to_owned());
                }
                "redact" => {
                    m.req_flag()?;
                    c.redact = true;
                }
                "nested" => {
                    m.req_flag()?;
                    c.nested = true;
                }
                o => bail!(m.sp, "unknown field attribute `{o}`"),
            }
        }
        if flat && ren.is_some() {
            bail!(
                fsp.unwrap_or_else(Span::call_site),
                "`flatten` conflicts with `rename`"
            );
        }
        check_borrows(&ty_toks, bor, skip, decl, borrowed)?;
        let wn = ident
            .as_deref()
            .map_or_else(String::new, |id| wire_name(id, ren.as_deref(), rule));
        out.push(Field {
            ident,
            ty: toks_str(&ty_toks),
            wire_name: wn,
            default: def,
            skip,
            skip_if,
            flatten: flat,
            constraints: c,
        });
    }
    Ok(out)
}

fn parse_variants(
    ts: TokenStream,
    rule: Option<RenameRule>,
    tagging: &EnumTagging,
    decl: &[String],
    borrowed: &mut Vec<String>,
) -> Result<Vec<Variant>, Error> {
    let (mut cur, mut out) = (Cursor::new(ts), Vec::new());
    while cur.peek().is_some() {
        let raw = parse_stury_attrs(&mut cur)?;
        if cur.peek().is_none() {
            break;
        }
        let (ident, sp) = cur.ident("enum variant")?;
        let (mut ren, mut ra, mut skip) = (None, None, false);
        for m in &raw {
            match m.key.as_str() {
                "rename" => ren = Some(m.req_str()?.0.to_owned()),
                "rename_all" => {
                    let (v, vsp) = m.req_str()?;
                    ra = Some(RenameRule::parse(v, vsp)?);
                }
                "skip" => {
                    m.req_flag()?;
                    skip = true;
                }
                o => bail!(m.sp, "unknown variant attribute `{o}`"),
            }
        }
        let mut vlts = Vec::new();
        let fields = if is_g(cur.peek(), Delimiter::Brace) {
            Fields::Named(parse_fields(
                cur.group(Delimiter::Brace, "struct variant")?.0,
                true,
                ra,
                decl,
                &mut vlts,
            )?)
        } else if is_g(cur.peek(), Delimiter::Parenthesis) {
            let tf = parse_fields(
                cur.group(Delimiter::Parenthesis, "tuple variant")?.0,
                false,
                None,
                decl,
                &mut vlts,
            )?;
            if matches!(tagging, EnumTagging::Internal { .. })
                && tf.iter().filter(|f| !f.skip).count() != 1
            {
                bail!(
                    sp,
                    "internally tagged enums do not support multi-field tuple variants"
                );
            }
            Fields::Tuple(tf)
        } else {
            if cur.eat('=') {
                let _ = cur.take_bal(false, false, |t| is_p(t, ','));
            }
            Fields::Unit
        };
        let has_redact = match &fields {
            Fields::Named(fs) | Fields::Tuple(fs) => {
                fs.iter().any(|f| !f.skip && f.constraints.redact)
            }
            Fields::Unit => false,
        };
        if has_redact {
            bail!(
                sp,
                "`#[stury(redact)]` is not supported on enum variant fields; redact the enclosing field or use `DumpOptions::redact_paths`"
            );
        }
        if !skip {
            push_uniq(borrowed, vlts);
        }
        let _ = cur.eat(',');
        out.push(Variant {
            wire_name: wire_name(&ident, ren.as_deref(), rule),
            ident,
            skip,
            fields,
        });
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::RenameRule;

    #[test]
    fn rename_rules_transform_identifiers() {
        assert_eq!(RenameRule::Camel.apply("server_port"), "serverPort");
        assert_eq!(RenameRule::Kebab.apply("server_port"), "server-port");
        assert_eq!(RenameRule::Pascal.apply("server_port"), "ServerPort");
        assert_eq!(
            RenameRule::ScreamingSnake.apply("serverPort"),
            "SERVER_PORT"
        );
        assert_eq!(RenameRule::Snake.apply("ServerPort"), "server_port");
    }
}
