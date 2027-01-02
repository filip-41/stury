//! Unified UTF-8 glob and wildcard matching supporting `*`, `?`, `[...]` classes, optional `**`
//! path matching, case-sensitivity toggles, escape conventions, and anti-DoS fuel caps
//! (`no_std + alloc`).

#![forbid(unsafe_code)]
#![deny(missing_docs)]

use alloc::string::String;
use alloc::vec::Vec;

/// Escape character convention recognized inside a glob pattern.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GlobEscape {
    /// No escape prefix (all non-wildcard characters match literally).
    None,
    /// POSIX backslash escape (`\x`).
    Backslash,
    /// Spreadsheet / Excel tilde escape (`~x`).
    Tilde,
}

/// Configuration for [`match_glob`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct GlobOptions {
    /// Match ASCII letters case-insensitively.
    pub case_insensitive: bool,
    /// Interpret `[abc]` / `[a-z]` / `[!a-z]` / `[^a-z]` character classes.
    pub char_classes: bool,
    /// Escape prefix syntax recognized in the pattern.
    pub escape: GlobEscape,
}

impl GlobOptions {
    /// Flat case-sensitive `*`/`?` glob with no escapes or character classes.
    pub const FLAT: Self = Self {
        case_insensitive: false,
        char_classes: false,
        escape: GlobEscape::None,
    };
    /// Excel/Calc ASCII case-insensitive `*`/`?` wildcard with `~` escapes.
    pub const EXCEL_CI: Self = Self {
        case_insensitive: true,
        char_classes: false,
        escape: GlobEscape::Tilde,
    };
    /// POSIX-style segment glob with character classes and `\` escapes.
    pub const fn path_segment(case_insensitive: bool) -> Self {
        Self {
            case_insensitive,
            char_classes: true,
            escape: GlobEscape::Backslash,
        }
    }
}

/// Returns the byte length of a valid `[...]` character class starting at byte 0 of `s`.
#[must_use]
pub fn class_end_bytes(s: &str) -> Option<usize> {
    let mut it = s.char_indices();
    (it.next()?.1 == '[').then_some(())?;
    let mut first = it.next()?;
    if matches!(first.1, '!' | '^') {
        first = it.next()?;
    }
    let mut cur = if first.1 == ']' {
        it.next()
    } else {
        Some(first)
    };
    while let Some((idx, ch)) = cur {
        if ch == '\\' {
            let _ = it.next()?;
        } else if ch == ']' {
            return Some(idx + 1);
        }
        cur = it.next();
    }
    None
}

#[inline]
fn fold_char(c: char, ic: bool) -> char {
    if ic { c.to_ascii_lowercase() } else { c }
}

#[inline]
fn is_escape(c: char, esc: GlobEscape) -> bool {
    matches!(
        (esc, c),
        (GlobEscape::Backslash, '\\') | (GlobEscape::Tilde, '~')
    )
}

#[inline]
fn spend_fuel(fuel: Option<&mut usize>, cost: usize) -> bool {
    fuel.is_none_or(|f| match f.checked_sub(cost) {
        Some(rem) => {
            *f = rem;
            true
        }
        None => false,
    })
}

fn match_char_class(p: &[char], ch: char, ic: bool) -> Option<(usize, bool)> {
    let neg = matches!(p.get(1), Some('!' | '^'));
    let body_start = 1 + usize::from(neg);
    let mut end = body_start + usize::from(p.get(body_start) == Some(&']'));
    while end < p.len() && p[end] != ']' {
        end += 1 + usize::from(p[end] == '\\' && end + 1 < p.len());
    }
    (end < p.len()).then_some(())?;
    let (body, tc, mut m, mut i) = (&p[body_start..end], fold_char(ch, ic), false, 0);
    let atom = |k: usize| {
        if body[k] == '\\' && k + 1 < body.len() {
            (fold_char(body[k + 1], ic), 2)
        } else {
            (fold_char(body[k], ic), 1)
        }
    };
    while i < body.len() {
        let (lo, step) = atom(i);
        if i + step + 1 < body.len() && body[i + step] == '-' {
            let (hi, hs) = atom(i + step + 1);
            m |= tc >= lo && tc <= hi;
            i += step + 1 + hs;
        } else {
            m |= tc == lo;
            i += step;
        }
    }
    Some((end + 1, m ^ neg))
}

fn match_no_qmark_fast(pat: &str, text: &str, opts: GlobOptions) -> Option<bool> {
    let (mut segs, mut cur, mut saw_star) = (Vec::new(), String::new(), false);
    let mut chars = pat.chars();
    while let Some(c) = chars.next() {
        if is_escape(c, opts.escape) {
            cur.push(fold_char(chars.next().unwrap_or(c), opts.case_insensitive));
        } else if c == '*' {
            if !saw_star || !cur.is_empty() {
                segs.push(core::mem::take(&mut cur));
            }
            saw_star = true;
        } else if c == '?' || (opts.char_classes && c == '[') {
            return None;
        } else {
            cur.push(fold_char(c, opts.case_insensitive));
        }
    }
    segs.push(cur);
    let txt: alloc::borrow::Cow<'_, str> = if opts.case_insensitive {
        alloc::borrow::Cow::Owned(text.chars().map(|c| c.to_ascii_lowercase()).collect())
    } else {
        alloc::borrow::Cow::Borrowed(text)
    };
    if !saw_star {
        return Some(*txt == segs[0]);
    }
    let Some(mut mid) = txt
        .strip_prefix(segs[0].as_str())
        .and_then(|r| r.strip_suffix(segs[segs.len() - 1].as_str()))
    else {
        return Some(false);
    };
    for seg in &segs[1..segs.len() - 1] {
        let Some(idx) = mid.find(seg.as_str()) else {
            return Some(false);
        };
        mid = &mid[idx + seg.len()..];
    }
    Some(true)
}

/// Returns `true` when `s` begins with an ASCII drive prefix such as `C:`.
#[inline]
#[must_use]
pub fn is_ascii_drive_prefix(s: &str) -> bool {
    let b = s.as_bytes();
    b.len() >= 2 && b[0].is_ascii_alphabetic() && b[1] == b':'
}

/// Matches a flat glob `pat` against `text` using `opts`, returning `None` if an explicit `fuel`
/// budget runs out (pass `None` for unbounded matching).
#[must_use]
pub fn match_glob(
    pat: &str,
    text: &str,
    opts: GlobOptions,
    fuel: Option<&mut usize>,
) -> Option<bool> {
    match_glob_inner(pat, text, opts, false, fuel)
}

fn match_glob_inner(
    pat: &str,
    text: &str,
    opts: GlobOptions,
    unclosed_literal: bool,
    mut fuel: Option<&mut usize>,
) -> Option<bool> {
    if !spend_fuel(
        fuel.as_deref_mut(),
        pat.len().saturating_add(text.len()).max(1),
    ) {
        return None;
    }
    if !opts.char_classes
        && let Some(hit) = match_no_qmark_fast(pat, text, opts)
    {
        return Some(hit);
    }
    let (p, s): (Vec<char>, Vec<char>) = (pat.chars().collect(), text.chars().collect());
    let ic = opts.case_insensitive;
    let eq = |a: char, b: char| fold_char(a, ic) == fold_char(b, ic);
    let last_rbracket = opts
        .char_classes
        .then(|| p.iter().rposition(|&c| c == ']'))
        .flatten();
    let (mut pi, mut si, mut star) = (0usize, 0usize, None::<(usize, usize)>);
    while si < s.len() {
        if !spend_fuel(fuel.as_deref_mut(), 1) {
            return None;
        }
        if pi < p.len() && p[pi] == '*' {
            (star, pi) = (Some((pi, si)), pi + 1);
            continue;
        }
        let step = match p.get(pi).copied() {
            None => None,
            Some('?') => Some(1),
            Some('[') if opts.char_classes => {
                if last_rbracket.is_some_and(|r| r >= pi + 2) {
                    match match_char_class(&p[pi..], s[si], ic) {
                        Some((end, true)) => Some(end),
                        Some((_, false)) => None,
                        None if unclosed_literal => eq('[', s[si]).then_some(1),
                        None => return Some(false),
                    }
                } else if unclosed_literal {
                    eq('[', s[si]).then_some(1)
                } else {
                    return Some(false);
                }
            }
            Some(c) if is_escape(c, opts.escape) && pi + 1 < p.len() => {
                eq(p[pi + 1], s[si]).then_some(2)
            }
            Some(c) => eq(c, s[si]).then_some(1),
        };
        if let Some(dp) = step {
            (pi, si) = (pi + dp, si + 1);
        } else if let Some((sp, ss)) = star {
            (si, star, pi) = (ss + 1, Some((sp, ss + 1)), sp + 1);
        } else {
            return Some(false);
        }
    }
    Some(p[pi..].iter().all(|&c| c == '*'))
}

/// Segment-aware UTF-8 path glob matcher supporting `*`, `?`, `**`, `[abc]`/`[a-z]`/`[!a-z]`, and
/// `\x` escapes.
#[must_use]
pub fn match_path_glob(pat: &str, text: &str, case_insensitive: bool) -> bool {
    let (p, t): (Vec<&str>, Vec<&str>) = (pat.split('/').collect(), text.split('/').collect());
    match_path_segments(&p, &t, GlobOptions::path_segment(case_insensitive), false)
}

/// Normalized path glob matcher converting `\` to `/`, stripping empty and `.` segments, treating
/// unclosed `[` literally, and allowing trailing `**` to match zero segments.
#[must_use]
pub fn match_normalized_path_glob(pat: &str, text: &str) -> bool {
    let pn = if pat.contains('\\') {
        alloc::borrow::Cow::Owned(pat.replace('\\', "/"))
    } else {
        alloc::borrow::Cow::Borrowed(pat)
    };
    let tn = if text.contains('\\') {
        alloc::borrow::Cow::Owned(text.replace('\\', "/"))
    } else {
        alloc::borrow::Cow::Borrowed(text)
    };
    if pn.starts_with('/') != tn.starts_with('/') {
        return false;
    }
    let p: Vec<&str> = pn
        .split('/')
        .filter(|s| !s.is_empty() && *s != ".")
        .collect();
    let t: Vec<&str> = tn
        .split('/')
        .filter(|s| !s.is_empty() && *s != ".")
        .collect();
    let opts = GlobOptions {
        case_insensitive: false,
        char_classes: true,
        escape: GlobEscape::None,
    };
    match_path_segments(&p, &t, opts, true)
}

fn match_path_segments(
    p: &[&str],
    t: &[&str],
    seg_opts: GlobOptions,
    normalize_mode: bool,
) -> bool {
    let (mut pi, mut ti, mut star) = (0usize, 0usize, None::<(usize, usize)>);
    while ti < t.len() {
        if pi < p.len() && p[pi] == "**" {
            while pi + 1 < p.len() && p[pi + 1] == "**" {
                pi += 1;
            }
            (star, pi) = (Some((pi, ti)), pi + 1);
        } else if pi < p.len()
            && ((normalize_mode && p[pi] == "*")
                || match_glob_inner(p[pi], t[ti], seg_opts, normalize_mode, None) == Some(true))
        {
            (pi, ti) = (pi + 1, ti + 1);
        } else if let Some((sp, st)) = star {
            (ti, star, pi) = (st + 1, Some((sp, st + 1)), sp + 1);
        } else {
            return false;
        }
    }
    if normalize_mode {
        while pi < p.len() && p[pi] == "**" {
            pi += 1;
        }
    }
    pi == p.len()
}

#[inline]
fn match_like_slice<T: Copy + Eq>(
    text: &[T],
    pat: &[T],
    pct: T,
    under: T,
    esc: Option<T>,
    eq: impl Fn(T, T) -> bool,
) -> bool {
    let is_esc_pct = |pi: usize| esc.is_some_and(|e| eq(pct, e)) && pi + 1 < pat.len();
    let (mut ti, mut pi, mut star_pi, mut star_ti) = (0usize, 0usize, None, 0usize);
    while ti < text.len() {
        if pi < pat.len() {
            let p = pat[pi];
            if esc.is_some_and(|e| eq(p, e)) && pi + 1 < pat.len() {
                if eq(text[ti], pat[pi + 1]) {
                    ti += 1;
                    pi += 2;
                    continue;
                }
            } else if p == pct {
                while pi < pat.len() && pat[pi] == pct && !is_esc_pct(pi) {
                    pi += 1;
                }
                (star_pi, star_ti) = (Some(pi), ti);
                continue;
            } else if p == under || eq(text[ti], p) {
                ti += 1;
                pi += 1;
                continue;
            }
        }
        if let Some(sp) = star_pi {
            star_ti += 1;
            (ti, pi) = (star_ti, sp);
        } else {
            return false;
        }
    }
    while pi < pat.len() && pat[pi] == pct && !is_esc_pct(pi) {
        pi += 1;
    }
    pi == pat.len()
}

/// Linear O(n + m) SQL `LIKE` / `ILIKE` matcher supporting `%`, `_`, and optional `ESCAPE` char.
#[allow(dead_code)]
#[must_use]
pub(crate) fn match_like(
    text: &str,
    pattern: &str,
    escape: Option<char>,
    case_insensitive: bool,
) -> bool {
    if text.is_ascii() && pattern.is_ascii() && escape.is_none_or(|c| c.is_ascii()) {
        return match_like_slice(
            text.as_bytes(),
            pattern.as_bytes(),
            b'%',
            b'_',
            escape.map(|c| c as u8),
            |a, b| {
                if case_insensitive {
                    a.eq_ignore_ascii_case(&b)
                } else {
                    a == b
                }
            },
        );
    }
    let norm = |s: &str| -> Vec<char> {
        if case_insensitive {
            s.chars().flat_map(char::to_lowercase).collect()
        } else {
            s.chars().collect()
        }
    };
    let (t, p) = (norm(text), norm(pattern));
    let esc = escape.map(|c| {
        if case_insensitive {
            c.to_lowercase().next().unwrap_or(c)
        } else {
            c
        }
    });
    match_like_slice(&t, &p, '%', '_', esc, |a, b| a == b)
}

/// Matches a pre-split segment pattern slice (`"*"` = one segment, `"**"` = zero or more segments)
/// against `path` (plus an optional trailing `extra` segment). When `prefix_match` is `true`,
/// matching stops as soon as all pattern segments are consumed.
#[must_use]
pub fn match_segment_slice<S: AsRef<str>>(
    pat: &[S],
    path: &[S],
    extra: Option<&str>,
    prefix_match: bool,
) -> bool {
    let len = path.len() + usize::from(extra.is_some());
    let seg = |i: usize| {
        if i < path.len() {
            path[i].as_ref()
        } else {
            extra.unwrap_or("")
        }
    };
    let (mut pi, mut si, mut star) = (0usize, 0usize, None::<(usize, usize)>);
    while pi < pat.len() || (!prefix_match && si < len) {
        if pi < pat.len() && pat[pi].as_ref() == "**" {
            (pi, star) = (pi + 1, Some((pi + 1, si)));
        } else if pi < pat.len() && si < len && {
            let p = pat[pi].as_ref();
            p == "*" || p == seg(si)
        } {
            (pi, si) = (pi + 1, si + 1);
        } else if let Some((sp, ss)) = star
            && ss < len
        {
            (pi, si, star) = (sp, ss + 1, Some((sp, ss + 1)));
        } else {
            return false;
        }
    }
    prefix_match || si == len
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn glob_modes_and_fuel() {
        assert_eq!(
            match_glob("a*c", "abbbc", GlobOptions::FLAT, None),
            Some(true)
        );
        assert_eq!(
            match_glob("a*c", "abbbd", GlobOptions::FLAT, None),
            Some(false)
        );
        assert_eq!(
            match_glob("foo~*bar", "FOO*BAR", GlobOptions::EXCEL_CI, None),
            Some(true)
        );
        assert_eq!(
            match_glob("foo~*bar", "FOOXBAR", GlobOptions::EXCEL_CI, None),
            Some(false)
        );
        assert_eq!(
            match_glob("a~", "A~", GlobOptions::EXCEL_CI, None),
            Some(true)
        );
        assert_eq!(
            match_glob("a~", "A", GlobOptions::EXCEL_CI, None),
            Some(false)
        );
        assert_eq!(
            match_glob("a?c", "abc", GlobOptions::FLAT, None),
            Some(true)
        );
        assert_eq!(
            match_glob("a?c", "abbc", GlobOptions::FLAT, None),
            Some(false)
        );
        let mut fuel = 1;
        assert_eq!(
            match_glob("a*b", "axxxb", GlobOptions::EXCEL_CI, Some(&mut fuel)),
            None
        );
        assert!(match_path_glob("src/**/*.json", "src/a/b/c.json", false));
        assert!(!match_path_glob("foo/**", "foo", false));
        assert!(match_path_glob("*é[α-ω]?.json", "caféβx.json", false));
        assert!(match_segment_slice(
            &["**", "etag"],
            &["deep", "nested"],
            Some("etag"),
            true
        ));
        assert!(match_segment_slice(
            &["a", "**"],
            &["a", "b", "c"],
            None,
            false
        ));
        assert!(match_segment_slice(&["a", "**"], &["a"], None, false));
        assert!(match_segment_slice(&["**", "a"], &["a", "a"], None, false));
        assert!(match_segment_slice(
            &["**", "a", "b"],
            &["a", "a", "b"],
            None,
            false
        ));
        assert!(!match_segment_slice(
            &["a", "**", "b"],
            &["a", "c"],
            None,
            false
        ));
    }
}
