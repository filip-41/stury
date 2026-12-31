//! Unconditional `no_std` SWAR integer parsing and strict RFC 8259 JSON number classification.

#![forbid(unsafe_code)]

use super::node_flags;

/// Parses 8 ASCII decimal digits into `0..=99_999_999` using branchless SWAR arithmetic.
#[inline(always)]
#[must_use]
pub(crate) fn parse_8_digits_swar(chunk: [u8; 8]) -> Option<u64> {
    let v = u64::from_le_bytes(chunk);
    let hi_err = (v & 0xF0F0_F0F0_F0F0_F0F0) ^ 0x3030_3030_3030_3030;
    let lo = v & 0x0F0F_0F0F_0F0F_0F0F;
    // Each byte of `lo` is in `0..=15`, so `+ 6` never carries across lanes; bit 4 is set iff > 9.
    let gt9_err = (lo + 0x0606_0606_0606_0606) & 0x1010_1010_1010_1010;
    if (hi_err | gt9_err) != 0 {
        return None;
    }
    let v2 = ((lo & 0x00FF_00FF_00FF_00FF) * 10) + ((lo >> 8) & 0x00FF_00FF_00FF_00FF);
    let v4 = ((v2 & 0x0000_FFFF_0000_FFFF) * 100) + ((v2 >> 16) & 0x0000_FFFF_0000_FFFF);
    Some(((v4 & 0x0000_0000_FFFF_FFFF) * 10_000) + (v4 >> 32))
}

/// Parses a non-empty slice of ASCII decimal digits into `u64` using SWAR 8-digit blocks.
#[inline(always)]
#[must_use]
pub(crate) fn parse_u64_digits_swar(digits: &[u8]) -> Option<u64> {
    if digits.is_empty() {
        return None;
    }
    if digits.len() <= 18 {
        // <= 18 decimal digits cannot overflow `u64` or `i64::MAX` (max 999_999_999_999_999_999).
        let mut val = 0u64;
        let mut rest = digits;
        while rest.len() >= 8 {
            let chunk: [u8; 8] = [
                rest[0], rest[1], rest[2], rest[3], rest[4], rest[5], rest[6], rest[7],
            ];
            val = val * 100_000_000 + parse_8_digits_swar(chunk)?;
            rest = &rest[8..];
        }
        for &b in rest {
            let d = b.wrapping_sub(b'0');
            if d > 9 {
                return None;
            }
            val = val * 10 + u64::from(d);
        }
        Some(val)
    } else {
        let mut val = 0u64;
        for &b in digits {
            let d = b.wrapping_sub(b'0');
            if d > 9 {
                return None;
            }
            val = val.checked_mul(10)?.checked_add(u64::from(d))?;
        }
        Some(val)
    }
}

/// Parses an ASCII signed 64-bit decimal integer with exact overflow checking (including
/// [`i64::MIN`]). When `ALLOW_PLUS` is `true`, accepts a leading `+`.
#[inline(always)]
#[must_use]
pub(crate) fn parse_i64_swar<const ALLOW_PLUS: bool>(bytes: &[u8]) -> Option<i64> {
    if bytes.is_empty() {
        return None;
    }
    let (neg, digits) = match bytes[0] {
        b'-' => (true, &bytes[1..]),
        b'+' if ALLOW_PLUS => (false, &bytes[1..]),
        _ => (false, bytes),
    };
    let acc = parse_u64_digits_swar(digits)?;
    if neg {
        const NEG_LIMIT: u64 = (i64::MAX as u64) + 1;
        if acc <= NEG_LIMIT {
            Some(0u64.wrapping_sub(acc) as i64)
        } else {
            None
        }
    } else if acc <= i64::MAX as u64 {
        Some(acc as i64)
    } else {
        None
    }
}

/// Validates strict RFC 8259 JSON number syntax (no leading zeros like `007`, no `+` sign,
/// no trailing `.`, no hex/Inf/NaN) and returns the corresponding [`node_flags`]
/// (`HAS_FRAC_OR_EXP`, `INT_FAST`, or `0` for `>= 19`-digit integers).
#[inline(always)]
#[must_use]
pub(crate) fn classify_strict_json_number(raw: &[u8]) -> Option<u16> {
    if raw.is_empty() || !matches!(raw[0], b'-' | b'0'..=b'9') {
        return None;
    }
    let s = raw.strip_prefix(b"-").unwrap_or(raw);
    if s.is_empty() {
        return None;
    }
    let (mut i, n) = (0usize, s.len());
    if s[0] == b'0' {
        i = 1;
    } else if s[0].is_ascii_digit() {
        while i < n && s[i].is_ascii_digit() {
            i += 1;
        }
    } else {
        return None;
    }
    let mut frac_or_exp = false;
    if i < n && s[i] == b'.' {
        frac_or_exp = true;
        i += 1;
        if i >= n || !s[i].is_ascii_digit() {
            return None;
        }
        while i < n && s[i].is_ascii_digit() {
            i += 1;
        }
    }
    if i < n && matches!(s[i], b'e' | b'E') {
        frac_or_exp = true;
        i += 1;
        if i < n && matches!(s[i], b'+' | b'-') {
            i += 1;
        }
        if i >= n || !s[i].is_ascii_digit() {
            return None;
        }
        while i < n && s[i].is_ascii_digit() {
            i += 1;
        }
    }
    if i != n {
        return None;
    }
    Some(if frac_or_exp {
        node_flags::HAS_FRAC_OR_EXP
    } else if n <= 18 {
        node_flags::INT_FAST
    } else {
        0
    })
}

/// Maps a signed `i64` to an unsigned order-preserving `u64` key.
#[inline]
#[must_use]
pub(crate) const fn i64_to_sortable_u64(v: i64) -> u64 {
    (v as u64) ^ (1u64 << 63)
}

/// Maps an `f64` into an order-preserving `u64` key for radix sort, total ordering, and hashing.
#[inline]
#[must_use]
pub const fn f64_to_sortable_u64(v: f64) -> u64 {
    let raw = v.to_bits();
    let abs = raw & 0x7fff_ffff_ffff_ffff;
    if abs > 0x7ff0_0000_0000_0000 {
        return 0;
    }
    if abs == 0 {
        return 1u64 << 63;
    }
    if (raw & (1u64 << 63)) != 0 {
        !raw
    } else {
        raw ^ (1u64 << 63)
    }
}

/// Maps an `f64` to an order-preserving `u64` key for `MIN`/`MAX` aggregation and KLL sketches
/// (`-inf < finite < +inf < NaN`, with `-0.0 == +0.0`).
#[inline(always)]
#[must_use]
pub(crate) const fn f64_to_minmax_u64(v: f64) -> u64 {
    if v.is_nan() {
        u64::MAX
    } else {
        f64_to_sortable_u64(v)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn swar_int_and_strict_json_number_classification() {
        assert_eq!(parse_8_digits_swar(*b"01234567"), Some(1_234_567));
        assert_eq!(parse_8_digits_swar(*b"99999999"), Some(99_999_999));
        assert_eq!(parse_8_digits_swar(*b"1234a678"), None);
        assert_eq!(
            parse_u64_digits_swar(b"18446744073709551615"),
            Some(u64::MAX)
        );
        assert_eq!(parse_u64_digits_swar(b"18446744073709551616"), None);
        assert_eq!(parse_i64_swar::<true>(b"+42"), Some(42));
        assert_eq!(parse_i64_swar::<false>(b"+42"), None);
        assert_eq!(
            parse_i64_swar::<false>(b"-9223372036854775808"),
            Some(i64::MIN)
        );

        assert_eq!(
            classify_strict_json_number(b"0"),
            Some(node_flags::INT_FAST)
        );
        assert_eq!(
            classify_strict_json_number(b"-0"),
            Some(node_flags::INT_FAST)
        );
        assert_eq!(
            classify_strict_json_number(b"-999999999999999999"),
            Some(node_flags::INT_FAST)
        );
        assert_eq!(classify_strict_json_number(b"1000000000000000000"), Some(0));
        assert_eq!(
            classify_strict_json_number(b"1.5"),
            Some(node_flags::HAS_FRAC_OR_EXP)
        );
        assert_eq!(
            classify_strict_json_number(b"1e+3"),
            Some(node_flags::HAS_FRAC_OR_EXP)
        );
        for bad in [
            b"" as &[u8],
            b"-",
            b"+1",
            b"00",
            b"-01",
            b"1.",
            b".5",
            b"1e",
            b"1e+",
            b"NaN",
        ] {
            assert_eq!(classify_strict_json_number(bad), None, "bad={bad:?}");
        }
    }
}
