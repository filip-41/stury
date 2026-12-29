//! Bounded regex-subset generator for `ops::synth` (`#![no_std] + alloc`,
//! `#![forbid(unsafe_code)]`).
//!
//! Supports literals, character classes (`[a-z0-9_]`), escapes (`\d`, `\w`, `\s`, `\-`),
//! quantifiers (`?`, `*`, `+`, `{m}`, `{m,n}`), grouping `(...)`, and alternation `a|b`.
//! Unsupported constructs or step counts exceeding `max_steps` return `Err` cleanly.

#![forbid(unsafe_code)]

use alloc::string::String;
use alloc::vec::Vec;

use crate::host::SplitMix64;

#[derive(Debug, Clone)]
enum PatNode {
    Alt(Vec<Vec<PatNode>>),
    Repeat {
        node: alloc::boxed::Box<PatNode>,
        min: usize,
        max: usize,
    },
    Literal(char),
    CharClass(Vec<char>),
}

/// Generates a deterministic string matching a bounded subset of regex syntax.
///
/// Rejects unsupported constructs (lookarounds, backreferences, Unicode properties) and
/// enforces `max_steps` and `max_len` bounds.
pub fn generate_pattern(
    pattern: &str,
    rng: &mut SplitMix64,
    max_steps: usize,
    max_len: usize,
) -> Result<String, String> {
    let mut parser = Parser {
        chars: pattern.chars().collect(),
        pos: 0,
        steps: 0,
        max_steps,
        group_depth: 0,
    };
    let nodes = parser.parse_alt(false)?;
    if parser.pos != parser.chars.len() {
        return Err(String::from("unexpected trailing pattern character"));
    }
    let mut out = String::new();
    let mut steps = 0usize;
    emit_alt(&nodes, rng, max_steps, max_len, &mut steps, &mut out)?;
    Ok(out)
}

const MAX_GROUP_DEPTH: usize = 64;

struct Parser {
    chars: Vec<char>,
    pos: usize,
    steps: usize,
    max_steps: usize,
    group_depth: usize,
}

impl Parser {
    fn bump_step(&mut self) -> Result<(), String> {
        self.steps = self.steps.saturating_add(1);
        if self.steps > self.max_steps {
            return Err(String::from("pattern exceeded max_pattern_steps"));
        }
        Ok(())
    }

    fn peek(&self) -> Option<char> {
        self.chars.get(self.pos).copied()
    }

    fn next_ch(&mut self) -> Option<char> {
        let c = self.peek()?;
        self.pos += 1;
        Some(c)
    }

    fn parse_alt(&mut self, in_group: bool) -> Result<PatNode, String> {
        let mut branches = Vec::new();
        loop {
            self.bump_step()?;
            let seq = self.parse_seq(in_group)?;
            branches.push(seq);
            if self.peek() == Some('|') {
                self.pos += 1;
            } else {
                break;
            }
        }
        Ok(PatNode::Alt(branches))
    }

    fn parse_seq(&mut self, in_group: bool) -> Result<Vec<PatNode>, String> {
        let mut items = Vec::new();
        while let Some(c) = self.peek() {
            if c == '|' || (in_group && c == ')') {
                break;
            }
            if c == '^' || c == '$' {
                // Anchors match at whole-string boundary in generator mode.
                self.pos += 1;
                continue;
            }
            self.bump_step()?;
            let atom = self.parse_atom()?;
            let node = self.parse_quantifier(atom)?;
            items.push(node);
        }
        Ok(items)
    }

    fn parse_atom(&mut self) -> Result<PatNode, String> {
        let Some(c) = self.next_ch() else {
            return Err(String::from("unexpected end of pattern"));
        };
        match c {
            '(' => {
                if self.peek() == Some('?') {
                    return Err(String::from("unsupported group modifier '(?...'"));
                }
                if self.group_depth >= MAX_GROUP_DEPTH {
                    return Err(String::from(
                        "pattern group nesting exceeded max depth (64)",
                    ));
                }
                self.group_depth += 1;
                let inner = self.parse_alt(true);
                self.group_depth -= 1;
                let inner = inner?;
                if self.next_ch() != Some(')') {
                    return Err(String::from("unclosed '(' in pattern"));
                }
                Ok(inner)
            }
            '[' => self.parse_class(),
            '\\' => self.parse_escape(),
            '.' => Ok(PatNode::CharClass(
                "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
                    .chars()
                    .collect(),
            )),
            ')' => Err(String::from("unexpected ')' in pattern")),
            '*' | '+' | '?' | '{' => Err(String::from("dangling quantifier in pattern")),
            lit => Ok(PatNode::Literal(lit)),
        }
    }

    fn parse_escape(&mut self) -> Result<PatNode, String> {
        let Some(c) = self.next_ch() else {
            return Err(String::from("trailing backslash in pattern"));
        };
        match c {
            'd' => Ok(PatNode::CharClass(('0'..='9').collect())),
            'w' => {
                let mut v: Vec<char> = ('a'..='z').collect();
                v.extend('A'..='Z');
                v.extend('0'..='9');
                v.push('_');
                Ok(PatNode::CharClass(v))
            }
            's' => Ok(PatNode::Literal(' ')),
            'n' => Ok(PatNode::Literal('\n')),
            'r' => Ok(PatNode::Literal('\r')),
            't' => Ok(PatNode::Literal('\t')),
            c if c.is_ascii_alphabetic() || c.is_ascii_digit() => {
                Err(String::from("unsupported regex escape sequence"))
            }
            other => Ok(PatNode::Literal(other)),
        }
    }

    fn parse_class(&mut self) -> Result<PatNode, String> {
        let mut chars = Vec::new();
        if self.peek() == Some('^') {
            return Err(String::from(
                "negated character class '[^...]' not supported",
            ));
        }
        while let Some(c) = self.next_ch() {
            self.bump_step()?;
            if c == ']' {
                if chars.is_empty() {
                    return Err(String::from("empty character class '[]'"));
                }
                return Ok(PatNode::CharClass(chars));
            }
            let (start, is_shorthand) = if c == '\\' {
                match self.next_ch() {
                    Some('d') => {
                        chars.extend('0'..='9');
                        ('\0', true)
                    }
                    Some('w') => {
                        chars.extend('a'..='z');
                        chars.extend('A'..='Z');
                        chars.extend('0'..='9');
                        chars.push('_');
                        ('\0', true)
                    }
                    Some('s') => {
                        chars.push(' ');
                        ('\0', true)
                    }
                    Some('n') => ('\n', false),
                    Some('r') => ('\r', false),
                    Some('t') => ('\t', false),
                    Some(e) if e.is_ascii_alphabetic() || e.is_ascii_digit() => {
                        return Err(String::from("unsupported escape inside character class"));
                    }
                    Some(e) => (e, false),
                    None => return Err(String::from("trailing backslash in character class")),
                }
            } else {
                (c, false)
            };
            if is_shorthand {
                if self.peek() == Some('-') && self.chars.get(self.pos + 1) != Some(&']') {
                    return Err(String::from(
                        "shorthand class cannot start a character range",
                    ));
                }
                continue;
            }
            if self.peek() == Some('-') && self.chars.get(self.pos + 1) != Some(&']') {
                self.pos += 1;
                let Some(end_raw) = self.next_ch() else {
                    return Err(String::from("unclosed character range"));
                };
                let end = if end_raw == '\\' {
                    match self.next_ch() {
                        Some('n') => '\n',
                        Some('r') => '\r',
                        Some('t') => '\t',
                        Some('s' | 'd' | 'w') => {
                            return Err(String::from(
                                "shorthand class cannot end a character range",
                            ));
                        }
                        Some(e) if e.is_ascii_alphabetic() || e.is_ascii_digit() => {
                            return Err(String::from("unsupported escape inside character class"));
                        }
                        Some(e) => e,
                        None => return Err(String::from("trailing backslash in range")),
                    }
                } else {
                    end_raw
                };
                if end < start {
                    return Err(String::from("reversed character range"));
                }
                let span = (end as u32).saturating_sub(start as u32);
                if span > 256 {
                    return Err(String::from("character range too wide"));
                }
                for code in (start as u32)..=(end as u32) {
                    if let Some(ch) = char::from_u32(code) {
                        chars.push(ch);
                    }
                }
            } else {
                chars.push(start);
            }
        }
        Err(String::from("unclosed '[' in pattern"))
    }

    fn parse_quantifier(&mut self, atom: PatNode) -> Result<PatNode, String> {
        match self.peek() {
            Some('?') => {
                self.pos += 1;
                Ok(PatNode::Repeat {
                    node: alloc::boxed::Box::new(atom),
                    min: 0,
                    max: 1,
                })
            }
            Some('*') => {
                self.pos += 1;
                Ok(PatNode::Repeat {
                    node: alloc::boxed::Box::new(atom),
                    min: 0,
                    max: 4,
                })
            }
            Some('+') => {
                self.pos += 1;
                Ok(PatNode::Repeat {
                    node: alloc::boxed::Box::new(atom),
                    min: 1,
                    max: 4,
                })
            }
            Some('{') => {
                self.pos += 1;
                let min = self.parse_uint()?;
                let max = if self.peek() == Some(',') {
                    self.pos += 1;
                    if self.peek() == Some('}') {
                        min.saturating_add(4)
                    } else {
                        self.parse_uint()?
                    }
                } else {
                    min
                };
                if self.next_ch() != Some('}') {
                    return Err(String::from("unclosed '{m,n}' quantifier"));
                }
                if max < min || max > 256 {
                    return Err(String::from("invalid quantifier bounds"));
                }
                Ok(PatNode::Repeat {
                    node: alloc::boxed::Box::new(atom),
                    min,
                    max,
                })
            }
            _ => Ok(atom),
        }
    }

    fn parse_uint(&mut self) -> Result<usize, String> {
        let mut val = 0usize;
        let mut saw = false;
        while let Some(c) = self.peek() {
            if let Some(d) = c.to_digit(10) {
                saw = true;
                val = val
                    .checked_mul(10)
                    .and_then(|v| v.checked_add(d as usize))
                    .ok_or_else(|| String::from("quantifier integer overflow"))?;
                self.pos += 1;
            } else {
                break;
            }
        }
        if !saw {
            return Err(String::from("expected integer in quantifier"));
        }
        Ok(val)
    }
}

fn emit_alt(
    node: &PatNode,
    rng: &mut SplitMix64,
    max_steps: usize,
    max_len: usize,
    steps: &mut usize,
    out: &mut String,
) -> Result<(), String> {
    *steps = steps.saturating_add(1);
    if *steps > max_steps {
        return Err(String::from("pattern exceeded max_pattern_steps"));
    }
    match node {
        PatNode::Alt(branches) => {
            if branches.is_empty() {
                return Ok(());
            }
            let idx = (rng.next_word() as usize) % branches.len();
            for child in &branches[idx] {
                if out.len() >= max_len {
                    break;
                }
                emit_alt(child, rng, max_steps, max_len, steps, out)?;
            }
        }
        PatNode::Repeat { node, min, max } => {
            let span = max.saturating_sub(*min).saturating_add(1);
            let count = min.saturating_add((rng.next_word() as usize) % span);
            for _ in 0..count {
                if out.len() >= max_len {
                    break;
                }
                emit_alt(node, rng, max_steps, max_len, steps, out)?;
            }
        }
        PatNode::Literal(ch) => {
            if out.len() + ch.len_utf8() <= max_len {
                out.push(*ch);
            }
        }
        PatNode::CharClass(chars) => {
            if !chars.is_empty() {
                let ch = chars[(rng.next_word() as usize) % chars.len()];
                if out.len() + ch.len_utf8() <= max_len {
                    out.push(ch);
                }
            }
        }
    }
    Ok(())
}
