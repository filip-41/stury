//! Format-preserving keyed pseudonymization transforms (`#![no_std] + alloc`,
//! `#![forbid(unsafe_code)]`).
//!
//! All tokens derive deterministically from length-prefixed domain-separated HMAC-SHA256 tags:
//! ```text
//! HMAC-SHA256(key,
//!     u32_le(len("stury-anon/v1")) || "stury-anon/v1"
//!     || u32_le(len(class_tag))    || class_tag
//!     || u32_le(len(scope))        || scope
//!     || u64_le(len(canonical))    || canonical)
//! ```
//! This module provides **keyed deterministic pseudonymization and heuristic sanitization**,
//! NOT formal FPE (FF1/FF3) and NOT formal Differential Privacy (ε-DP).

#![forbid(unsafe_code)]

use alloc::format;
use alloc::string::String;
use alloc::vec::Vec;

use crate::io::checksum::{HmacSha256, hmac_sha256};

const DOMAIN: &[u8] = b"stury-anon/v1";
const KEY_FP_DOMAIN: &[u8] = b"stury-anon-kfp/v1";
const DATE_SHIFT_DOMAIN: &[u8] = b"stury-anon/date-shift/v1";
const HEX_LOWER: &[u8; 16] = b"0123456789abcdef";

/// Computes a length-prefixed, domain-separated HMAC-SHA256 tag.
#[must_use]
pub fn derive_tag(key: &[u8], class_tag: &str, scope: &str, canonical: &[u8]) -> [u8; 32] {
    let mut mac = HmacSha256::new(key);
    mac.update(&(DOMAIN.len() as u32).to_le_bytes());
    mac.update(DOMAIN);
    mac.update(&(class_tag.len() as u32).to_le_bytes());
    mac.update(class_tag.as_bytes());
    mac.update(&(scope.len() as u32).to_le_bytes());
    mac.update(scope.as_bytes());
    mac.update(&(canonical.len() as u64).to_le_bytes());
    mac.update(canonical);
    mac.finalize()
}

/// Computes the non-secret 16-hex-char fingerprint of `key` (first 8 bytes of keyed HMAC).
#[must_use]
pub fn key_fingerprint(key: &[u8]) -> String {
    let tag = hmac_sha256(key, KEY_FP_DOMAIN);
    bytes_to_hex(&tag[..8])
}

/// Encodes `bytes` as lowercase hexadecimal.
#[must_use]
pub(crate) fn bytes_to_hex(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(HEX_LOWER[(b >> 4) as usize] as char);
        out.push(HEX_LOWER[(b & 0x0f) as usize] as char);
    }
    out
}

/// Canonicalizes a decimal/numeric text representation so `100`, `100.0`, `1e2`, and `-0.0`
/// all hash identically under HMAC-SHA256.
#[must_use]
pub fn canonicalize_number(raw: &str) -> String {
    let s = raw.trim();
    if s.is_empty() {
        return String::new();
    }
    // Parse exact decimal / scientific notation without precision loss.
    let (neg, rest) = if let Some(r) = s.strip_prefix('-') {
        (true, r)
    } else if let Some(r) = s.strip_prefix('+') {
        (false, r)
    } else {
        (false, s)
    };
    let (mant, exp_str) = match rest.find(['e', 'E']) {
        Some(idx) => (&rest[..idx], Some(&rest[idx + 1..])),
        None => (rest, None),
    };
    let (int_part, frac_part) = match mant.split_once('.') {
        Some((i, f)) => (i, f),
        None => (mant, ""),
    };
    if int_part.is_empty() && frac_part.is_empty() {
        return String::from(s);
    }
    if !int_part.bytes().all(|b| b.is_ascii_digit())
        || !frac_part.bytes().all(|b| b.is_ascii_digit())
    {
        return String::from(s);
    }
    let exp: i64 = match exp_str {
        Some(e) => match e.parse::<i64>() {
            Ok(v) => v,
            Err(_) => return String::from(s),
        },
        None => 0,
    };
    // Collect significant digits and trim leading/trailing zeros.
    let mut digits = Vec::with_capacity(int_part.len() + frac_part.len());
    digits.extend_from_slice(int_part.as_bytes());
    digits.extend_from_slice(frac_part.as_bytes());
    let Some(first_nz) = digits.iter().position(|&b| b != b'0') else {
        return String::from("0");
    };
    let last_nz = digits.iter().rposition(|&b| b != b'0').unwrap_or(first_nz);
    let sig = &digits[first_nz..=last_nz];
    // Position of decimal point relative to start of `sig` (i.e. value = 0.sig * 10^dec_pos).
    let raw_dec_pos = (int_part.len() as i64).saturating_sub(first_nz as i64);
    let dec_pos = raw_dec_pos.saturating_add(exp);
    // Avoid giant expansions for extreme exponents.
    if dec_pos.unsigned_abs() > 256 {
        let mut out = String::new();
        if neg {
            out.push('-');
        }
        out.push(sig[0] as char);
        if sig.len() > 1 {
            out.push('.');
            for &b in &sig[1..] {
                out.push(b as char);
            }
        }
        out.push('e');
        out.push_str(&format!("{}", dec_pos.saturating_sub(1)));
        return out;
    }
    let mut out = String::new();
    if neg {
        out.push('-');
    }
    if dec_pos <= 0 {
        out.push_str("0.");
        for _ in 0..(-dec_pos) {
            out.push('0');
        }
        for &b in sig {
            out.push(b as char);
        }
    } else if (dec_pos as usize) >= sig.len() {
        for &b in sig {
            out.push(b as char);
        }
        for _ in 0..((dec_pos as usize) - sig.len()) {
            out.push('0');
        }
    } else {
        let split = dec_pos as usize;
        for &b in &sig[..split] {
            out.push(b as char);
        }
        out.push('.');
        for &b in &sig[split..] {
            out.push(b as char);
        }
    }
    out
}

/// Converts a 4-byte chunk from `tag[off..off+4]` into a `u32`.
#[inline]
fn tag_u32(tag: &[u8; 32], off: usize) -> u32 {
    u32::from_le_bytes([tag[off], tag[off + 1], tag[off + 2], tag[off + 3]])
}

/// Converts an 8-byte chunk from `tag[off..off+8]` into a `u64`.
#[inline]
fn tag_u64(tag: &[u8; 32], off: usize) -> u64 {
    u64::from_le_bytes([
        tag[off],
        tag[off + 1],
        tag[off + 2],
        tag[off + 3],
        tag[off + 4],
        tag[off + 5],
        tag[off + 6],
        tag[off + 7],
    ])
}

/// Pseudonymizes an email address into an RFC 2606 `.invalid` address.
#[must_use]
pub fn anon_email(key: &[u8], scope: &str, value: &str) -> String {
    let canonical = value.trim().to_ascii_lowercase();
    let tag = derive_tag(key, "email", scope, canonical.as_bytes());
    const ALNUM: &[u8] = b"abcdefghijklmnopqrstuvwxyz0123456789";
    let mut local = String::with_capacity(8);
    for i in 0..8 {
        local.push(ALNUM[(tag[i] as usize) % ALNUM.len()] as char);
    }
    let mut domain = String::with_capacity(6);
    for i in 8..14 {
        domain.push(ALNUM[(tag[i] as usize) % 26] as char);
    }
    format!("{local}@{domain}.invalid")
}

/// Parses a dotted-quad IPv4 address strictly.
fn parse_ipv4(s: &str) -> Option<[u8; 4]> {
    let mut octets = [0u8; 4];
    let mut it = s.trim().split('.');
    for slot in &mut octets {
        let part = it.next()?;
        if part.is_empty() || part.len() > 3 || !part.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
        *slot = part.parse::<u8>().ok()?;
    }
    it.next().is_none().then_some(octets)
}

/// Pseudonymizes an IPv4 address.
///
/// Defaults to RFC 5737 documentation blocks (`192.0.2.0/24`, `198.51.100.0/24`, `203.0.113.0/24`)
/// unless `preserve_prefix` or `full_ip_space` is specified.
#[must_use]
pub fn anon_ipv4(
    key: &[u8],
    scope: &str,
    value: &str,
    preserve_prefix: Option<u8>,
    full_ip_space: bool,
) -> String {
    let trimmed = value.trim();
    let tag = derive_tag(key, "ipv4", scope, trimmed.as_bytes());
    if let (Some(orig), Some(pfx)) = (parse_ipv4(trimmed), preserve_prefix) {
        let bits = pfx.min(32);
        let orig_u = u32::from_be_bytes(orig);
        let hash_u = tag_u32(&tag, 0);
        let mask = if bits == 0 {
            0u32
        } else {
            u32::MAX << (32 - bits)
        };
        let out = (orig_u & mask) | (hash_u & !mask);
        let b = out.to_be_bytes();
        return format!("{}.{}.{}.{}", b[0], b[1], b[2], b[3]);
    }
    if full_ip_space {
        let b = tag_u32(&tag, 0).to_be_bytes();
        return format!("{}.{}.{}.{}", b[0], b[1], b[2], b[3]);
    }
    // RFC 5737 documentation TEST-NET blocks.
    const NETS: [[u8; 3]; 3] = [[192, 0, 2], [198, 51, 100], [203, 0, 113]];
    let net = NETS[(tag[0] as usize) % NETS.len()];
    format!("{}.{}.{}.{}", net[0], net[1], net[2], tag[1])
}

/// Pseudonymizes an IPv6 address into the RFC 3849 documentation prefix `2001:db8::/32`.
#[must_use]
pub fn anon_ipv6(key: &[u8], scope: &str, value: &str) -> String {
    let canonical = value.trim().to_ascii_lowercase();
    let tag = derive_tag(key, "ipv6", scope, canonical.as_bytes());
    let g = |i: usize| u16::from_be_bytes([tag[i], tag[i + 1]]);
    format!(
        "2001:db8:{:x}:{:x}:{:x}:{:x}:{:x}:{:x}",
        g(0),
        g(2),
        g(4),
        g(6),
        g(8),
        g(10)
    )
}

/// Pseudonymizes a UUID into a valid lowercase RFC 4122/9562 v4-formatted UUID.
#[must_use]
pub fn anon_uuid(key: &[u8], scope: &str, value: &str) -> String {
    let canonical = value.trim().to_ascii_lowercase();
    let tag = derive_tag(key, "uuid", scope, canonical.as_bytes());
    let mut b = [0u8; 16];
    b.copy_from_slice(&tag[..16]);
    b[6] = 0x40 | (b[6] & 0x0f); // version 4
    b[8] = 0x80 | (b[8] & 0x3f); // RFC 4122 variant
    let mut out = String::with_capacity(36);
    for (i, &byte) in b.iter().enumerate() {
        if matches!(i, 4 | 6 | 8 | 10) {
            out.push('-');
        }
        out.push(HEX_LOWER[(byte >> 4) as usize] as char);
        out.push(HEX_LOWER[(byte & 0x0f) as usize] as char);
    }
    out
}

/// Pseudonymizes a phone number while preserving `+`, punctuation, and exact digit count across
/// international lengths.
///
/// Returns `(pseudonymized, used_na_555_01xx)` so callers can warn that NA `555-01xx` mode has
/// only 100 unique subscriber values (birthday collision at ~12 inputs).
#[must_use]
pub fn anon_phone(key: &[u8], scope: &str, value: &str, full_hash: bool) -> (String, bool) {
    let mut canonical = String::with_capacity(value.len());
    let mut digit_count = 0usize;
    let mut first_digit = None;
    for ch in value.chars() {
        if ch == '+' && canonical.is_empty() {
            canonical.push('+');
        } else if ch.is_ascii_digit() {
            if first_digit.is_none() {
                first_digit = Some(ch);
            }
            digit_count += 1;
            canonical.push(ch);
        }
    }
    let tag = derive_tag(key, "phone", scope, canonical.as_bytes());
    let is_na = !full_hash
        && ((digit_count == 10 && !canonical.starts_with('+'))
            || (digit_count == 11 && first_digit == Some('1')));
    let mut digits = Vec::with_capacity(digit_count);
    if is_na {
        if digit_count == 11 {
            digits.push(b'1');
        }
        // Keep a deterministic valid-looking synthetic area code (excluding 0/1 start).
        let npa_d0 = b'2' + (tag[0] % 8);
        let npa_d1 = b'0' + (tag[1] % 10);
        let npa_d2 = b'0' + (tag[2] % 10);
        digits.extend_from_slice(&[npa_d0, npa_d1, npa_d2]);
        // Reserved fictional NA range 555-0100..=555-0199 (100 unique subscriber values).
        digits.extend_from_slice(b"55501");
        digits.push(b'0' + (tag[3] % 10));
        digits.push(b'0' + (tag[4] % 10));
    } else {
        for i in 0..digit_count {
            let b = tag[i % 32].wrapping_add((i / 32) as u8);
            let d = if i == 0 && digit_count > 1 {
                b'1' + (b % 9)
            } else {
                b'0' + (b % 10)
            };
            digits.push(d);
        }
    }
    let mut out = String::with_capacity(value.len());
    let mut di = 0usize;
    for ch in value.chars() {
        if ch.is_ascii_digit() {
            if di < digits.len() {
                out.push(digits[di] as char);
                di += 1;
            }
        } else {
            out.push(ch);
        }
    }
    (out, is_na)
}

/// Preserves Unicode character length and ASCII character classes (`A-Z`, `a-z`, `0-9`).
#[must_use]
pub fn anon_string_shape(key: &[u8], scope: &str, value: &str) -> String {
    let tag = derive_tag(key, "string-shape", scope, value.as_bytes());
    let mut out = String::with_capacity(value.len());
    for (idx, ch) in value.chars().enumerate() {
        let mut t = tag[idx % 32].wrapping_add((idx / 32).wrapping_mul(37) as u8);
        if idx >= 32 {
            // Mix position across additional bytes for long strings.
            t ^= tag[(idx * 7 + 3) % 32];
        }
        let mapped = if ch.is_ascii_uppercase() {
            (b'A' + (t % 26)) as char
        } else if ch.is_ascii_lowercase() {
            (b'a' + (t % 26)) as char
        } else if ch.is_ascii_digit() {
            (b'0' + (t % 10)) as char
        } else if ch.is_ascii() {
            ch
        } else {
            // Map non-ASCII letters/chars deterministically to lowercase ASCII to avoid leaking script/raw codepoint.
            (b'a' + (t % 26)) as char
        };
        out.push(mapped);
    }
    out
}

/// Emits a fixed-shape keyed token `anon_<16-hex>`.
#[must_use]
pub fn anon_token(key: &[u8], scope: &str, value: &str) -> String {
    let tag = derive_tag(key, "token", scope, value.as_bytes());
    let mut out = String::with_capacity(21);
    out.push_str("anon_");
    out.push_str(&bytes_to_hex(&tag[..8]));
    out
}

/// Pure `no_std` floor for finite `f64` values (no `libm` dependency required).
#[inline]
pub(crate) fn floor_f64(x: f64) -> f64 {
    const TWO_52: f64 = 4_503_599_627_370_496.0;
    if !x.is_finite() || x.abs() >= TWO_52 {
        return x;
    }
    let t = (x as i64) as f64;
    if t > x { t - 1.0 } else { t }
}

/// Deterministic numeric bucketing: `floor(x / width) * width`.
#[must_use]
pub fn anon_numeric_bucket(value: f64, width: f64) -> Option<f64> {
    if !value.is_finite() || !width.is_finite() || width <= 0.0 {
        return None;
    }
    let floored = floor_f64(value / width) * width;
    if floored == 0.0 {
        Some(0.0)
    } else {
        floored.is_finite().then_some(floored)
    }
}

/// Deterministic canonicalized relative numeric jitter (heuristic, NOT formal ε-DP).
#[must_use]
pub fn anon_numeric_jitter(key: &[u8], scope: &str, raw_num: &str, rel: f64) -> Option<f64> {
    if !rel.is_finite() || rel < 0.0 {
        return None;
    }
    let canon = canonicalize_number(raw_num);
    let x: f64 = canon.parse().ok()?;
    if !x.is_finite() {
        return None;
    }
    if x == 0.0 || rel == 0.0 {
        return Some(0.0 + x); // normalizes -0.0 to +0.0
    }
    let tag = derive_tag(key, "numeric-jitter", scope, canon.as_bytes());
    let u = (tag_u64(&tag, 0) as f64) / (u64::MAX as f64); // [0, 1]
    let delta = (u * 2.0 - 1.0) * rel;
    let out = x * (1.0 + delta);
    if !out.is_finite() {
        return None;
    }
    Some(if out == 0.0 { 0.0 } else { out })
}

// ============================================================================
// Gregorian civil date arithmetic (Howard Hinnant exact algorithms, no_std)
// ============================================================================

/// Returns days since `1970-01-01` for a valid Gregorian `(year, month, day)`.
#[inline]
const fn days_from_civil(y: i32, m: u32, d: u32) -> i64 {
    let y = y as i64 - if m <= 2 { 1 } else { 0 };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = (y - era * 400) as u64;
    let mp = if m > 2 { m - 3 } else { m + 9 } as u64;
    let doy = (153 * mp + 2) / 5 + d as u64 - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe as i64 - 719_468
}

/// Converts days since `1970-01-01` back to Gregorian `(year, month, day)`.
#[inline]
const fn civil_from_days(z: i64) -> (i32, u32, u32) {
    let z = z + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = y + if m <= 2 { 1 } else { 0 };
    (y as i32, m as u32, d as u32)
}

pub(crate) const MIN_CIVIL_DAYS: i64 = days_from_civil(1, 1, 1);
pub(crate) const MAX_CIVIL_DAYS: i64 = days_from_civil(9999, 12, 31);
/// Maximum supported absolute day shift across the Gregorian `[0001-01-01, 9999-12-31]` range.
pub(crate) const MAX_DATE_SHIFT_DAYS: i32 = 3_652_059;

#[inline]
const fn is_leap_year(y: i32) -> bool {
    (y % 4 == 0 && y % 100 != 0) || (y % 400 == 0)
}

#[inline]
const fn days_in_month(y: i32, m: u32) -> u32 {
    match m {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 => {
            if is_leap_year(y) {
                29
            } else {
                28
            }
        }
        _ => 0,
    }
}

/// Derives a consistent signed day shift in `[-max_days, +max_days]` for `entity_scope`.
///
/// Clamps `max_days` magnitude to `MAX_DATE_SHIFT_DAYS` (`3_652_059`, full Gregorian span).
#[must_use]
pub fn derive_date_shift_days(key: &[u8], entity_scope: &str, max_days: i32) -> i32 {
    let m = max_days.unsigned_abs().min(MAX_DATE_SHIFT_DAYS as u32);
    if m == 0 {
        return 0;
    }
    let span = u64::from(m).saturating_mul(2).saturating_add(1);
    let mut mac = HmacSha256::new(key);
    mac.update(&(DATE_SHIFT_DOMAIN.len() as u32).to_le_bytes());
    mac.update(DATE_SHIFT_DOMAIN);
    mac.update(&(entity_scope.len() as u32).to_le_bytes());
    mac.update(entity_scope.as_bytes());
    let tag = mac.finalize();
    let idx = tag_u64(&tag, 0) % span;
    (idx as i64 - i64::from(m)) as i32
}

/// Shifts an ISO-8601 date (`YYYY-MM-DD`) or date-time (`YYYY-MM-DD[T ]HH:MM:SS...`) by
/// `shift_days`, clamping to `[0001-01-01, 9999-12-31]` and preserving time/fractional/TZ suffix.
///
/// Returns `(shifted, clamped)` or `None` if `value` does not begin with a valid ISO date.
#[must_use]
pub fn anon_date_shift(value: &str, shift_days: i32) -> Option<(String, bool)> {
    let bytes = value.as_bytes();
    if bytes.len() < 10 || bytes[4] != b'-' || bytes[7] != b'-' {
        return None;
    }
    if bytes.len() > 10 && !matches!(bytes[10], b'T' | b't' | b' ') {
        return None;
    }
    if !bytes[0..4].iter().all(|b| b.is_ascii_digit())
        || !bytes[5..7].iter().all(|b| b.is_ascii_digit())
        || !bytes[8..10].iter().all(|b| b.is_ascii_digit())
    {
        return None;
    }
    let year: i32 = value[0..4].parse().ok()?;
    let month: u32 = value[5..7].parse().ok()?;
    let day: u32 = value[8..10].parse().ok()?;
    if !(1..=9999).contains(&year) || !(1..=12).contains(&month) {
        return None;
    }
    if day == 0 || day > days_in_month(year, month) {
        return None;
    }
    let base_days = days_from_civil(year, month, day);
    let raw_target = base_days.saturating_add(i64::from(shift_days));
    let clamped = !(MIN_CIVIL_DAYS..=MAX_CIVIL_DAYS).contains(&raw_target);
    let target = raw_target.clamp(MIN_CIVIL_DAYS, MAX_CIVIL_DAYS);
    let (ny, nm, nd) = civil_from_days(target);
    let mut out = format!("{ny:04}-{nm:02}-{nd:02}");
    out.push_str(&value[10..]);
    Some((out, clamped))
}
