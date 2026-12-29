//! Opt-in PII/sensitive-field heuristic detector (`#![no_std] + alloc`, `#![forbid(unsafe_code)]`).
//!
//! Emits only aggregate class counts and hit rates per field path — NEVER raw values.

#![forbid(unsafe_code)]

use alloc::collections::BTreeMap;
use alloc::string::String;
use alloc::vec::Vec;

use super::AnonClass;

/// Aggregate detection statistics for a single field path (contains zero raw values).
#[derive(Debug, Clone, PartialEq)]
pub struct DetectionFinding {
    /// Logical dotted or pointer field path.
    pub path: String,
    /// Suggested anonymization class.
    pub suggested_class: AnonClass,
    /// Number of non-null scalar values inspected at this path.
    pub inspected: u64,
    /// Number of values matching `suggested_class`.
    pub matched: u64,
    /// Whether the suggestion came from a field-name heuristic in addition to/instead of value shape.
    pub name_hint: bool,
}

#[derive(Debug, Default)]
struct PathCounters {
    inspected: u64,
    email: u64,
    ipv4: u64,
    ipv6: u64,
    uuid: u64,
    phone: u64,
    date: u64,
}

/// Stateful streaming detector accumulating per-path class hit counts with zero raw value retention.
#[derive(Debug, Default)]
pub struct Detector {
    paths: BTreeMap<String, PathCounters>,
}

impl Detector {
    /// Creates an empty [`Detector`].
    #[must_use]
    pub fn new() -> Self {
        Self::default()
    }

    /// Observes a single string value at `path`. Raw bytes are never stored.
    pub fn observe_str(&mut self, path: &str, value: &str) {
        let c = self.paths.entry(String::from(path)).or_default();
        c.inspected = c.inspected.saturating_add(1);
        let s = value.trim();
        if s.is_empty() {
            return;
        }
        if looks_like_email(s) {
            c.email = c.email.saturating_add(1);
        } else if looks_like_uuid(s) {
            c.uuid = c.uuid.saturating_add(1);
        } else if looks_like_ipv4(s) {
            c.ipv4 = c.ipv4.saturating_add(1);
        } else if looks_like_ipv6(s) {
            c.ipv6 = c.ipv6.saturating_add(1);
        } else if looks_like_iso_date(s) {
            c.date = c.date.saturating_add(1);
        } else if looks_like_phone(s) {
            c.phone = c.phone.saturating_add(1);
        }
    }

    /// Finalizes aggregate detection findings sorted by field path.
    #[must_use]
    pub fn findings(&self) -> Vec<DetectionFinding> {
        let mut out = Vec::new();
        for (path, c) in &self.paths {
            if c.inspected == 0 {
                continue;
            }
            let leaf = if let Some(rest) = path.strip_prefix('/') {
                let seg = rest.rsplit('/').next().unwrap_or(rest);
                super::unescape_json_pointer_seg(seg).to_ascii_lowercase()
            } else {
                path.rsplit('.')
                    .next()
                    .unwrap_or(path.as_str())
                    .to_ascii_lowercase()
            };
            let candidates = [
                (AnonClass::Email, c.email),
                (AnonClass::Uuid, c.uuid),
                (
                    AnonClass::Ipv4 {
                        preserve_prefix: None,
                        full_ip_space: false,
                    },
                    c.ipv4,
                ),
                (AnonClass::Ipv6, c.ipv6),
                (AnonClass::DateShift { max_days: 30 }, c.date),
                (AnonClass::Phone { full_hash: false }, c.phone),
            ];
            let best = candidates
                .into_iter()
                .filter(|&(_, hits)| hits > 0 && hits.saturating_mul(2) >= c.inspected)
                .max_by_key(|&(_, hits)| hits);
            if let Some((cls, hits)) = best {
                out.push(DetectionFinding {
                    path: path.clone(),
                    suggested_class: cls,
                    inspected: c.inspected,
                    matched: hits,
                    name_hint: false,
                });
            } else if let Some(cls) = field_name_hint(&leaf) {
                out.push(DetectionFinding {
                    path: path.clone(),
                    suggested_class: cls,
                    inspected: c.inspected,
                    matched: 0,
                    name_hint: true,
                });
            }
        }
        out
    }
}

fn field_name_hint(leaf: &str) -> Option<AnonClass> {
    if leaf.contains("email") || leaf == "mail" {
        Some(AnonClass::Email)
    } else if leaf == "ip" || leaf.ends_with("_ip") || leaf.contains("ipv4") {
        Some(AnonClass::Ipv4 {
            preserve_prefix: None,
            full_ip_space: false,
        })
    } else if leaf.contains("ipv6") {
        Some(AnonClass::Ipv6)
    } else if leaf == "uuid" || leaf.ends_with("_uuid") || leaf == "guid" {
        Some(AnonClass::Uuid)
    } else if leaf.contains("phone") || leaf == "tel" || leaf == "mobile" {
        Some(AnonClass::Phone { full_hash: false })
    } else if leaf.contains("password")
        || leaf.contains("secret")
        || leaf.contains("api_key")
        || leaf.contains("apikey")
        || leaf == "ssn"
        || leaf.ends_with("_ssn")
    {
        Some(AnonClass::Redact)
    } else if leaf == "token" || leaf.ends_with("_token") {
        Some(AnonClass::Token)
    } else {
        None
    }
}

fn looks_like_email(s: &str) -> bool {
    let Some((local, domain)) = s.split_once('@') else {
        return false;
    };
    !local.is_empty()
        && !domain.is_empty()
        && !domain.contains('@')
        && !s.bytes().any(|b| b.is_ascii_whitespace())
        && domain.contains('.')
        && !domain.starts_with('.')
        && !domain.ends_with('.')
}

fn looks_like_uuid(s: &str) -> bool {
    let b = s.as_bytes();
    if b.len() != 36 {
        return false;
    }
    for (i, &ch) in b.iter().enumerate() {
        if matches!(i, 8 | 13 | 18 | 23) {
            if ch != b'-' {
                return false;
            }
        } else if !ch.is_ascii_hexdigit() {
            return false;
        }
    }
    true
}

fn looks_like_ipv4(s: &str) -> bool {
    let mut parts = 0usize;
    for part in s.split('.') {
        if part.is_empty() || part.len() > 3 || !part.bytes().all(|b| b.is_ascii_digit()) {
            return false;
        }
        if part.parse::<u8>().is_err() {
            return false;
        }
        parts += 1;
    }
    parts == 4
}

fn looks_like_ipv6(s: &str) -> bool {
    if !s.contains(':') || s.contains(":::") || s.bytes().any(|b| b.is_ascii_whitespace()) {
        return false;
    }
    let valid_hex_group =
        |g: &str| (1..=4).contains(&g.len()) && g.bytes().all(|b| b.is_ascii_hexdigit());
    let (has_comp, left, right) = match s.split_once("::") {
        Some((l, r)) => {
            if r.contains("::") {
                return false;
            }
            (true, l, r)
        }
        None => (false, s, ""),
    };
    let count_groups = |part: &str, allow_ipv4_tail: bool| -> Option<usize> {
        if part.is_empty() {
            return Some(0);
        }
        let segs: Vec<&str> = part.split(':').collect();
        let mut count = 0usize;
        for (i, &seg) in segs.iter().enumerate() {
            if seg.contains('.') {
                if allow_ipv4_tail && i + 1 == segs.len() && looks_like_ipv4(seg) {
                    count += 2;
                } else {
                    return None;
                }
            } else if valid_hex_group(seg) {
                count += 1;
            } else {
                return None;
            }
        }
        Some(count)
    };
    let Some(lc) = count_groups(left, !has_comp) else {
        return false;
    };
    let Some(rc) = count_groups(right, has_comp) else {
        return false;
    };
    let total = lc + rc;
    if has_comp { total < 8 } else { total == 8 }
}

fn looks_like_iso_date(s: &str) -> bool {
    let b = s.as_bytes();
    if b.len() < 10 || b[4] != b'-' || b[7] != b'-' {
        return false;
    }
    if !b[0..4].iter().all(|c| c.is_ascii_digit())
        || !b[5..7].iter().all(|c| c.is_ascii_digit())
        || !b[8..10].iter().all(|c| c.is_ascii_digit())
    {
        return false;
    }
    b.len() == 10 || matches!(b[10], b'T' | b't' | b' ')
}

fn looks_like_phone(s: &str) -> bool {
    let digits = s.bytes().filter(|b| b.is_ascii_digit()).count();
    (8..=15).contains(&digits)
        && s.bytes()
            .all(|b| b.is_ascii_digit() || matches!(b, b'+' | b'-' | b' ' | b'(' | b')' | b'.'))
}
