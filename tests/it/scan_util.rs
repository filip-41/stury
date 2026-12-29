//! Shared comment/string stripper and `#[cfg(test)]` mask scanner for architecture tests.

use std::fs;
use std::path::{Path, PathBuf};

pub(crate) fn collect_rs(dir: &Path, out: &mut Vec<PathBuf>) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let p = entry.path();
        if p.is_dir() {
            collect_rs(&p, out);
        } else if p.extension().is_some_and(|e| e == "rs") {
            out.push(p);
        }
    }
}

/// Strips `//` line comments and nested `/* ... */` block comments, optionally replacing string
/// and char/byte literals with `' '`, preserving exact 1-to-1 byte offsets, newlines, and valid
/// UTF-8 code points.
pub(crate) fn strip_comments(src: &str, strip_literals: bool) -> String {
    let bytes = src.as_bytes();
    let mut out = String::with_capacity(src.len());
    let blank_span = |out: &mut String, span: &[u8]| {
        for &b in span {
            out.push(if b == b'\n' { '\n' } else { ' ' });
        }
    };
    let mut i = 0;
    let mut block_depth = 0usize;
    while i < bytes.len() {
        if block_depth > 0 {
            if i + 1 < bytes.len() && bytes[i] == b'/' && bytes[i + 1] == b'*' {
                block_depth += 1;
                out.push_str("  ");
                i += 2;
            } else if i + 1 < bytes.len() && bytes[i] == b'*' && bytes[i + 1] == b'/' {
                block_depth -= 1;
                out.push_str("  ");
                i += 2;
            } else {
                out.push(if bytes[i] == b'\n' { '\n' } else { ' ' });
                i += 1;
            }
            continue;
        }
        if i + 1 < bytes.len() && bytes[i] == b'/' && bytes[i + 1] == b'/' {
            let start = i;
            while i < bytes.len() && bytes[i] != b'\n' {
                i += 1;
            }
            blank_span(&mut out, &bytes[start..i]);
            continue;
        }
        if i + 1 < bytes.len() && bytes[i] == b'/' && bytes[i + 1] == b'*' {
            block_depth = 1;
            out.push_str("  ");
            i += 2;
            continue;
        }
        if (bytes[i] == b'r' || (bytes[i] == b'b' && i + 1 < bytes.len() && bytes[i + 1] == b'r'))
            && let Some(end_idx) = try_skip_raw_string(bytes, i)
        {
            if strip_literals {
                blank_span(&mut out, &bytes[i..end_idx]);
            } else {
                out.push_str(&src[i..end_idx]);
            }
            i = end_idx;
            continue;
        }
        if bytes[i] == b'"' {
            let start = i;
            i += 1;
            while i < bytes.len() {
                if bytes[i] == b'\\' {
                    i = (i + 2).min(bytes.len());
                    continue;
                }
                if bytes[i] == b'"' {
                    i += 1;
                    break;
                }
                i += 1;
            }
            if strip_literals {
                blank_span(&mut out, &bytes[start..i]);
            } else {
                out.push_str(&src[start..i]);
            }
            continue;
        }
        // Char or byte literals (`'a'`, `'\''`, `b'"'`, `b'{'`, `b'}'`, `b'\x41'`, `'\u{1f}'`).
        let lit_open = if bytes[i] == b'b' && i + 1 < bytes.len() && bytes[i + 1] == b'\'' {
            Some(i + 1)
        } else if bytes[i] == b'\'' {
            Some(i)
        } else {
            None
        };
        if let Some(q) = lit_open
            && let Some(end_idx) = try_skip_char_or_byte_lit(src, q)
        {
            if strip_literals {
                blank_span(&mut out, &bytes[i..end_idx]);
            } else {
                out.push_str(&src[i..end_idx]);
            }
            i = end_idx;
            continue;
        }
        let ch = src[i..].chars().next().expect("valid UTF-8 char");
        out.push(ch);
        i += ch.len_utf8();
    }
    out
}

pub(crate) fn strip_comments_and_strings(src: &str) -> String {
    strip_comments(src, true)
}

fn try_skip_raw_string(bytes: &[u8], start: usize) -> Option<usize> {
    let mut j = if bytes[start] == b'b' {
        start + 2
    } else {
        start + 1
    };
    let mut hashes = 0usize;
    while j < bytes.len() && bytes[j] == b'#' {
        hashes += 1;
        j += 1;
    }
    if j >= bytes.len() || bytes[j] != b'"' {
        return None;
    }
    j += 1;
    while j < bytes.len() {
        if bytes[j] == b'"' {
            let mut k = 0;
            while k < hashes && j + 1 + k < bytes.len() && bytes[j + 1 + k] == b'#' {
                k += 1;
            }
            if k == hashes {
                return Some(j + 1 + hashes);
            }
        }
        j += 1;
    }
    Some(bytes.len())
}

fn try_skip_char_or_byte_lit(src: &str, open_quote: usize) -> Option<usize> {
    let bytes = src.as_bytes();
    let after = open_quote + 1;
    if after >= bytes.len() {
        return None;
    }
    if bytes[after] == b'\\' {
        let mut j = after + 2;
        if j < bytes.len() && bytes[j] == b'\'' {
            return Some(j + 1);
        }
        // Handle `\xNN` and `\u{...}` escapes without eating lifetimes.
        let esc = bytes.get(after + 1).copied()?;
        if esc == b'x' && after + 4 < bytes.len() && bytes[after + 4] == b'\'' {
            return Some(after + 5);
        }
        if esc == b'u' && bytes.get(after + 2) == Some(&b'{') {
            j = after + 3;
            while j < bytes.len() && bytes[j] != b'}' && bytes[j] != b'\n' {
                j += 1;
            }
            if j + 1 < bytes.len() && bytes[j] == b'}' && bytes[j + 1] == b'\'' {
                return Some(j + 2);
            }
        }
        return None;
    }
    let ch = src[after..].chars().next()?;
    let end = after + ch.len_utf8();
    (bytes.get(end) == Some(&b'\'')).then_some(end + 1)
}

pub(crate) fn line_at(src: &str, byte_offset: usize) -> usize {
    src[..byte_offset.min(src.len())]
        .bytes()
        .filter(|&b| b == b'\n')
        .count()
        + 1
}

fn cfg_expr_requires_test(expr: &[u8]) -> bool {
    let expr = expr.trim_ascii();
    if expr == b"test" {
        return true;
    }
    let Some(rest) = expr.strip_prefix(b"all") else {
        return false;
    };
    let rest = rest.trim_ascii_start();
    let Some(args) = rest.strip_prefix(b"(").and_then(|s| s.strip_suffix(b")")) else {
        return false;
    };
    let mut depth = 0usize;
    let mut tok_start = 0usize;
    for idx in 0..=args.len() {
        match args.get(idx).copied() {
            Some(b'(') => depth += 1,
            Some(b')') => {
                if depth == 0 {
                    return false;
                }
                depth -= 1;
            }
            Some(b',') | None if depth == 0 => {
                if cfg_expr_requires_test(&args[tok_start..idx]) {
                    return true;
                }
                tok_start = idx + 1;
            }
            _ => {}
        }
    }
    false
}

/// If `bytes[start..]` begins with `#[cfg(test)]` or nested `#[cfg(all(..., test, ...))]`
/// (tolerating ASCII whitespace around delimiters), returns the byte index right after `]`.
fn match_cfg_test_attr(bytes: &[u8], start: usize) -> Option<usize> {
    if bytes.get(start) != Some(&b'#') {
        return None;
    }
    let mut j = start + 1;
    while j < bytes.len() && bytes[j].is_ascii_whitespace() {
        j += 1;
    }
    if bytes.get(j) != Some(&b'[') {
        return None;
    }
    j += 1;
    while j < bytes.len() && bytes[j].is_ascii_whitespace() {
        j += 1;
    }
    if !bytes[j..].starts_with(b"cfg") {
        return None;
    }
    j += 3;
    while j < bytes.len() && bytes[j].is_ascii_whitespace() {
        j += 1;
    }
    if bytes.get(j) != Some(&b'(') {
        return None;
    }
    let inner_start = j + 1;
    let mut paren = 1usize;
    j = inner_start;
    while j < bytes.len() && paren > 0 {
        match bytes[j] {
            b'(' => paren += 1,
            b')' => paren -= 1,
            _ => {}
        }
        j += 1;
    }
    if paren != 0 {
        return None;
    }
    let inner_end = j - 1;
    while j < bytes.len() && bytes[j].is_ascii_whitespace() {
        j += 1;
    }
    if bytes.get(j) != Some(&b']') {
        return None;
    }
    let end = j + 1;
    cfg_expr_requires_test(&bytes[inner_start..inner_end]).then_some(end)
}

fn next_ident(bytes: &[u8], mut i: usize) -> Option<(&[u8], usize)> {
    while i < bytes.len() && bytes[i].is_ascii_whitespace() {
        i += 1;
    }
    if i >= bytes.len() || !(bytes[i].is_ascii_alphabetic() || bytes[i] == b'_') {
        return None;
    }
    let start = i;
    i += 1;
    while i < bytes.len() && (bytes[i].is_ascii_alphanumeric() || bytes[i] == b'_') {
        i += 1;
    }
    Some((&bytes[start..i], i))
}

/// Returns `true` when the item beginning at `pos` (immediately after attributes) is a
/// semicolon-terminated statement item (`const` value, `static`, `type`, `use`, `let`), vs a
/// block/generic item (`fn`, `struct`, `enum`, `impl`, `trait`, `mod`, `union`, etc.).
fn is_semicolon_item(bytes: &[u8], mut pos: usize) -> bool {
    if let Some((b"pub", mut after_pub)) = next_ident(bytes, pos) {
        while after_pub < bytes.len() && bytes[after_pub].is_ascii_whitespace() {
            after_pub += 1;
        }
        if bytes.get(after_pub) == Some(&b'(') {
            let mut paren = 1usize;
            after_pub += 1;
            while after_pub < bytes.len() && paren > 0 {
                match bytes[after_pub] {
                    b'(' => paren += 1,
                    b')' => paren -= 1,
                    _ => {}
                }
                after_pub += 1;
            }
        }
        pos = after_pub;
    }
    loop {
        let Some((kw, after_kw)) = next_ident(bytes, pos) else {
            return false;
        };
        match kw {
            b"default" | b"unsafe" | b"async" | b"extern" => pos = after_kw,
            b"const" => {
                if let Some((next_kw, _)) = next_ident(bytes, after_kw)
                    && matches!(next_kw, b"fn" | b"unsafe" | b"extern")
                {
                    pos = after_kw;
                    continue;
                }
                return true;
            }
            b"static" | b"type" | b"use" | b"let" => return true,
            _ => return false,
        }
    }
}

/// Computes for each byte offset whether it falls inside an item/block annotated with `#[cfg(test)]`
/// or `#[cfg(all(..., test, ...))]`.
pub(crate) fn compute_test_mask(clean: &str) -> Vec<bool> {
    let bytes = clean.as_bytes();
    let mut mask = vec![false; bytes.len()];
    let mut i = 0;
    while i < bytes.len() {
        if let Some(attr_end) = match_cfg_test_attr(bytes, i) {
            let mut j = attr_end;
            loop {
                while j < bytes.len() && bytes[j].is_ascii_whitespace() {
                    j += 1;
                }
                if j < bytes.len() && bytes[j] == b'#' {
                    let mut bracket = 0usize;
                    while j < bytes.len() {
                        if bytes[j] == b'[' {
                            bracket += 1;
                        } else if bytes[j] == b']' {
                            bracket = bracket.saturating_sub(1);
                            if bracket == 0 {
                                j += 1;
                                break;
                            }
                        }
                        j += 1;
                    }
                    continue;
                }
                break;
            }
            let stmt_item = is_semicolon_item(bytes, j);
            let mut depth = 0usize;
            let mut bracket_depth = 0usize;
            let mut paren_depth = 0usize;
            let mut angle_depth = 0usize;
            let mut saw_brace = false;
            while j < bytes.len() {
                match bytes[j] {
                    b'{' => {
                        depth += 1;
                        if !stmt_item && bracket_depth == 0 && paren_depth == 0 && angle_depth == 0
                        {
                            saw_brace = true;
                        }
                    }
                    b'}' => {
                        depth = depth.saturating_sub(1);
                        if !stmt_item
                            && saw_brace
                            && depth == 0
                            && bracket_depth == 0
                            && paren_depth == 0
                            && angle_depth == 0
                        {
                            j += 1;
                            break;
                        }
                    }
                    b'[' => bracket_depth += 1,
                    b']' => bracket_depth = bracket_depth.saturating_sub(1),
                    b'(' => paren_depth += 1,
                    b')' => paren_depth = paren_depth.saturating_sub(1),
                    b'<' if !stmt_item
                        && !saw_brace
                        && depth == 0
                        && bracket_depth == 0
                        && paren_depth == 0 =>
                    {
                        angle_depth += 1;
                    }
                    b'>' if !stmt_item
                        && !saw_brace
                        && depth == 0
                        && bracket_depth == 0
                        && paren_depth == 0 =>
                    {
                        let prev = j.checked_sub(1).and_then(|k| bytes.get(k)).copied();
                        if !matches!(prev, Some(b'-' | b'=')) {
                            angle_depth = angle_depth.saturating_sub(1);
                        }
                    }
                    b';' if depth == 0
                        && bracket_depth == 0
                        && paren_depth == 0
                        && (stmt_item || (!saw_brace && angle_depth == 0)) =>
                    {
                        j += 1;
                        break;
                    }
                    _ => {}
                }
                j += 1;
            }
            for m in &mut mask[i..j.min(bytes.len())] {
                *m = true;
            }
            i = j;
        } else {
            i += 1;
        }
    }
    mask
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn compute_test_mask_handles_array_type_semicolons_in_signatures_and_consts() {
        let src = "\
fn prod_before() {}
#[cfg(test)]
fn helper(x: [u8; 4]) -> ([u8; 4], usize) {
    let arr = [0u8; 4];
    (arr, x.len())
}
#[cfg(test)]
const ARR: [u8; 4] = [0; 4];
fn prod_after() {}
";
        let clean = strip_comments_and_strings(src);
        let mask = compute_test_mask(&clean);

        let before_pos = src.find("fn prod_before").unwrap();
        let helper_body_pos = src.find("let arr").unwrap();
        let helper_end_pos = src.find("x.len()").unwrap();
        let const_val_pos = src.find("[0; 4]").unwrap();
        let after_pos = src.find("fn prod_after").unwrap();

        assert!(!mask[before_pos], "prod_before must not be masked");
        assert!(mask[helper_body_pos], "helper body must be masked");
        assert!(mask[helper_end_pos], "helper return expr must be masked");
        assert!(
            mask[const_val_pos],
            "const array initializer must be masked"
        );
        assert!(!mask[after_pos], "prod_after must not be masked");
    }

    #[test]
    fn compute_test_mask_handles_braces_inside_brackets_and_parens() {
        let src = "\
fn prod_before() {}
#[cfg(test)]
fn helper(x: [u8; { 2 + 2 }]) {
    fn scalar_bytes() {}
}
#[cfg(test)]
const PAIR: (S, S) = (S { a: 1 }, S { a: 2 });
fn prod_after() {}
";
        let clean = strip_comments_and_strings(src);
        let mask = compute_test_mask(&clean);

        let before_pos = src.find("fn prod_before").unwrap();
        let scalar_bytes_pos = src.find("fn scalar_bytes").unwrap();
        let first_struct_pos = src.find("S { a: 1 }").unwrap();
        let second_struct_pos = src.find("S { a: 2 }").unwrap();
        let after_pos = src.find("fn prod_after").unwrap();

        assert!(!mask[before_pos], "prod_before must not be masked");
        assert!(
            mask[scalar_bytes_pos],
            "fn body after const-generic array length braces must be masked"
        );
        assert!(
            mask[first_struct_pos],
            "first tuple struct literal must be masked"
        );
        assert!(
            mask[second_struct_pos],
            "second tuple struct literal must be masked"
        );
        assert!(!mask[after_pos], "prod_after must not be masked");
    }

    #[test]
    fn compute_test_mask_handles_generic_const_braces_and_if_else_const_items() {
        let src = "\
fn prod_before() {}
#[cfg(test)]
fn helper<T: Bar<{ 1 + 1 }>>() -> i32 {
    fn scalar_bytes() {}
    0
}
#[cfg(test)]
const X: usize = if cfg!(unix) { 1 } else { fn scalar_bytes() {} 2 };
#[cfg(test)]
pub(crate) const fn const_fn_helper<F: Fn() -> Bar<{ 1 + 1 }>>() -> usize {
    if 1 < 2 {
        fn scalar_bytes() {}
    }
    1
}
#[cfg(test)]
pub(crate) use foo::{a, b};
fn prod_after() {}
";
        let clean = strip_comments_and_strings(src);
        let mask = compute_test_mask(&clean);

        let before_pos = src.find("fn prod_before").unwrap();
        let after_pos = src.find("fn prod_after").unwrap();
        assert!(!mask[before_pos], "prod_before must not be masked");
        assert!(!mask[after_pos], "prod_after must not be masked");

        let mut search_from = 0;
        let mut found = 0;
        while let Some(rel) = src[search_from..].find("fn scalar_bytes") {
            let pos = search_from + rel;
            assert!(
                mask[pos],
                "scalar_bytes occurrence #{found} at byte {pos} must be masked"
            );
            search_from = pos + 1;
            found += 1;
        }
        assert_eq!(found, 3);
        let use_pos = src.find("foo::{a, b};").unwrap();
        assert!(mask[use_pos], "use item with braces must be masked");
    }

    #[test]
    fn compute_test_mask_handles_cfg_test_let_statement_with_if_else_braces() {
        let src = "\
fn prod_before() {
    #[cfg(test)] let x = if cond { 1 } else { fn scalar_bytes() {} 2 };
    let y = 3;
}
";
        let clean = strip_comments_and_strings(src);
        let mask = compute_test_mask(&clean);

        let before_pos = src.find("fn prod_before").unwrap();
        let scalar_bytes_pos = src.find("fn scalar_bytes").unwrap();
        let after_pos = src.find("let y = 3").unwrap();

        assert!(!mask[before_pos], "prod_before must not be masked");
        assert!(
            mask[scalar_bytes_pos],
            "else branch inside #[cfg(test)] let statement must be masked"
        );
        assert!(!mask[after_pos], "statement after let must not be masked");
    }
}
