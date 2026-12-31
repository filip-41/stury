//! Canonical proleptic Gregorian calendar arithmetic, ISO-8601 / RFC 3339 parsing and formatting,
//! and RFC 3339 / XSD date, time, and duration validators (`no_std + alloc`).

#![forbid(unsafe_code)]
#![deny(missing_docs)]

use alloc::string::String;

/// Number of microseconds in one 24-hour UTC day.
pub const MICROS_PER_DAY: i64 = 86_400_000_000;

/// Returns `true` if proleptic Gregorian `year` is a leap year.
#[inline]
#[must_use]
pub const fn is_leap(y: i64) -> bool {
    (y % 4 == 0 && y % 100 != 0) || y % 400 == 0
}

/// Returns the number of days in proleptic Gregorian `(y, m)` (`0` when `m` is not in `1..=12`).
#[inline]
#[must_use]
pub const fn days_in_month(y: i64, m: u32) -> u32 {
    match m {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 => 28 + is_leap(y) as u32,
        _ => 0,
    }
}

/// Howard Hinnant `days_from_civil` in full `i128` range (zero overflow for any `i64` inputs).
#[inline]
#[must_use]
pub const fn days_from_civil_i128(year: i64, month: i64, day: i64) -> i128 {
    let adj_m = month as i128 - 1;
    let y = year as i128 + adj_m.div_euclid(12);
    let m = (adj_m.rem_euclid(12) + 1) as u32;
    let y1 = y - if m <= 2 { 1 } else { 0 };
    let era = if y1 >= 0 { y1 } else { y1 - 399 } / 400;
    let yoe = (y1 - era * 400) as u64;
    let doy = (153 * (if m > 2 { m - 3 } else { m + 9 }) as u64 + 2) / 5;
    era * 146_097 + (yoe * 365 + yoe / 4 - yoe / 100 + doy) as i128 + day as i128 - 1 - 719_468
}

/// Howard Hinnant `days_from_civil` for valid proleptic Gregorian `(year, month 1..=12, day)`.
#[inline]
#[must_use]
pub const fn days_from_civil_i64(year: i64, month: u32, day: u32) -> i64 {
    days_from_civil_i128(year, month as i64, day as i64) as i64
}

/// Howard Hinnant `civil_from_days` converting days since `1970-01-01` to `(year, month, day)`.
#[inline]
#[must_use]
pub const fn civil_from_days_i64(z: i64) -> (i64, u32, u32) {
    let z = z as i128 + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let m = (if mp < 10 { mp + 3 } else { mp - 9 }) as u32;
    (
        (yoe as i128 + era * 400 + if m <= 2 { 1 } else { 0 }) as i64,
        m,
        d,
    )
}

#[inline]
pub(crate) fn parse_ascii_u32(b: &[u8]) -> Option<u32> {
    if b.is_empty() || !b.iter().all(u8::is_ascii_digit) {
        return None;
    }
    b.iter().try_fold(0u32, |v, &c| {
        v.checked_mul(10)?.checked_add(u32::from(c - b'0'))
    })
}

#[inline]
fn parse_2_ascii_digits(a: u8, b: u8) -> Option<i64> {
    (a.is_ascii_digit() && b.is_ascii_digit())
        .then(|| i64::from(a - b'0') * 10 + i64::from(b - b'0'))
}

#[inline]
const fn scale_epoch_ts(sec: i128, mul: i128, add: u32, unit: u32) -> Option<(i64, u32, u16)> {
    let s = match sec.checked_mul(mul) {
        Some(v) => v,
        None => return None,
    };
    let t = match s.checked_add(add as i128) {
        Some(v) => v,
        None => return None,
    };
    if t < i64::MIN as i128 || t > i64::MAX as i128 {
        None
    } else {
        Some((t as i64, unit, 1))
    }
}

#[inline]
const fn epoch_to_timestamp64(sec: i128, nsec: u32) -> Option<(i64, u32, u16)> {
    if let Some(v) = scale_epoch_ts(sec, 1_000_000_000, nsec, 3) {
        return Some(v);
    }
    if let Some(v) = scale_epoch_ts(sec, 1_000_000, nsec / 1_000, 2) {
        return Some(v);
    }
    if sec < i64::MIN as i128 || sec > i64::MAX as i128 {
        None
    } else {
        Some((sec as i64, 0, 1))
    }
}

/// Parses a timezone offset prefix (`Z`/`z`, `±HH:MM`, `±HHMM`, or optional `±HH`) and returns
/// `(offset_secs, bytes_consumed)`.
#[must_use]
pub fn parse_tz_offset(rest: &str, allow_2digit: bool) -> Option<(i64, usize)> {
    let b = rest.as_bytes();
    match *b.first()? {
        b'Z' | b'z' => return Some((0, 1)),
        b'+' | b'-' => {}
        _ => return None,
    }
    let sign = if b[0] == b'-' { -1i64 } else { 1i64 };
    let after = &b[1..];
    let (th, tm, used) = if after.len() >= 5 && after[2] == b':' {
        (
            parse_2_ascii_digits(after[0], after[1])?,
            parse_2_ascii_digits(after[3], after[4])?,
            6,
        )
    } else if after.len() >= 4 && (!allow_2digit || after[2].is_ascii_digit()) {
        (
            parse_2_ascii_digits(after[0], after[1])?,
            parse_2_ascii_digits(after[2], after[3])?,
            5,
        )
    } else if allow_2digit && after.len() >= 2 {
        (parse_2_ascii_digits(after[0], after[1])?, 0, 3)
    } else {
        return None;
    };
    (th <= 23 && tm <= 59).then_some((sign * (th * 3600 + tm * 60), used))
}

/// Parses an ISO-8601 calendar date (`[-]YYYY-MM-DD`) into Unix epoch days (`Date32`).
#[must_use]
pub fn parse_iso_date32(s: &str) -> Option<i32> {
    let s = s.trim();
    let (neg, rest) = s.strip_prefix('-').map_or((false, s), |r| (true, r));
    let (y_s, after) = rest.split_once('-')?;
    let (m_s, d_s) = after.split_once('-')?;
    let y = i64::from(parse_ascii_u32(y_s.as_bytes())?) * if neg { -1 } else { 1 };
    let (m, d) = (
        parse_ascii_u32(m_s.as_bytes())?,
        parse_ascii_u32(d_s.as_bytes())?,
    );
    if !(1..=12).contains(&m) || d == 0 || d > days_in_month(y, m) {
        return None;
    }
    i32::try_from(days_from_civil_i128(y, i64::from(m), i64::from(d))).ok()
}

/// Parses an ISO-8601 date or timestamp into UTC microseconds since `1970-01-01T00:00:00Z`.
#[must_use]
pub fn parse_iso_timestamp_us(s: &str) -> Option<i64> {
    let s = s.trim();
    if let Some(d) = parse_iso_date32(s) {
        return i64::from(d).checked_mul(MICROS_PER_DAY);
    }
    let (date_s, time_s) = s.split_once(['T', 't', ' '])?;
    let days = parse_iso_date32(date_s)?;
    let (mut t, mut tz_sec) = (time_s.trim(), 0i64);
    if let Some(st) = t.strip_suffix(['Z', 'z']) {
        t = st;
    } else if let Some(pos) = t.rfind(['+', '-']) {
        let (tz, used) = parse_tz_offset(&t[pos..], true)?;
        if pos + used != t.len() {
            return None;
        }
        (tz_sec, t) = (tz, &t[..pos]);
    }
    let (hms, frac) = t.split_once('.').map_or((t, None), |(a, b)| (a, Some(b)));
    let mut parts = hms.split(':');
    let (h, m, sec) = (
        parse_ascii_u32(parts.next()?.as_bytes())?,
        parse_ascii_u32(parts.next()?.as_bytes())?,
        parts
            .next()
            .map_or(Some(0), |x| parse_ascii_u32(x.as_bytes()))?,
    );
    if parts.next().is_some() || h > 23 || m > 59 || sec > 59 {
        return None;
    }
    let mut micro = 0u32;
    if let Some(f) = frac {
        if f.is_empty() || !f.bytes().all(|c| c.is_ascii_digit()) {
            return None;
        }
        let mut mul = 100_000u32;
        for c in f.bytes().take(6) {
            micro += u32::from(c - b'0') * mul;
            mul /= 10;
        }
    }
    let tz_us = tz_sec.checked_mul(1_000_000)?;
    i64::from(days)
        .checked_mul(MICROS_PER_DAY)?
        .checked_add(i64::from(h) * 3_600_000_000)?
        .checked_add(i64::from(m) * 60_000_000)?
        .checked_add(i64::from(sec) * 1_000_000)?
        .checked_add(i64::from(micro))?
        .checked_sub(tz_us)
}

/// Parsed components of an RFC 3339 date-time byte slice.
#[allow(dead_code)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Rfc3339Parts<'a> {
    /// Proleptic Gregorian year (`0000..=9999`).
    pub year: i64,
    /// Month (`1..=12`).
    pub month: u32,
    /// Day of month (`1..=days_in_month(year, month)`).
    pub day: u32,
    /// Hour (`0..=23`).
    pub hour: u32,
    /// Minute (`0..=59`).
    pub minute: u32,
    /// Second (`0..=60`, where `60` is a leap second).
    pub second: u32,
    /// Raw ASCII fractional-second digit slice (empty when no `.` fraction is present).
    pub frac_digits: &'a [u8],
    /// Timezone offset east of UTC in seconds (`-86_340..=86_340`).
    pub tz_offset_secs: i64,
}

/// Parses an RFC 3339 date-time byte slice into [`Rfc3339Parts`].
///
/// When `strict_case` is `true` (RFC 8949 §3.4.1), requires uppercase `'T'` separator and
/// uppercase `'Z'` UTC designator; when `false`, accepts `'T'`/`'t'`/`' '` and `'Z'`/`'z'`.
#[must_use]
pub(crate) fn parse_rfc3339_parts(b: &[u8], strict_case: bool) -> Option<Rfc3339Parts<'_>> {
    if b.len() < 20
        || b[4] != b'-'
        || b[7] != b'-'
        || b[13] != b':'
        || b[16] != b':'
        || !(b[10] == b'T' || (!strict_case && matches!(b[10], b't' | b' ')))
    {
        return None;
    }
    let (year, month, day) = (
        i64::from(parse_ascii_u32(&b[0..4])?),
        parse_ascii_u32(&b[5..7])?,
        parse_ascii_u32(&b[8..10])?,
    );
    let (hour, minute, second) = (
        parse_ascii_u32(&b[11..13])?,
        parse_ascii_u32(&b[14..16])?,
        parse_ascii_u32(&b[17..19])?,
    );
    if day < 1 || day > days_in_month(year, month) || hour > 23 || minute > 59 || second > 60 {
        return None;
    }
    let mut pos = 19usize;
    let frac_digits = if b.get(pos) == Some(&b'.') {
        pos += 1;
        let st = pos;
        while b.get(pos).is_some_and(u8::is_ascii_digit) {
            pos += 1;
        }
        if pos == st {
            return None;
        }
        &b[st..pos]
    } else {
        &[]
    };
    let tz_offset_secs = match *b.get(pos)? {
        b'Z' if pos + 1 == b.len() => 0,
        b'z' if !strict_case && pos + 1 == b.len() => 0,
        sg @ (b'+' | b'-') if pos + 6 == b.len() && b[pos + 3] == b':' => {
            let (th, tm) = (
                parse_ascii_u32(&b[pos + 1..pos + 3])?,
                parse_ascii_u32(&b[pos + 4..pos + 6])?,
            );
            if th > 23 || tm > 59 {
                return None;
            }
            (i64::from(th) * 3600 + i64::from(tm) * 60) * if sg == b'-' { -1 } else { 1 }
        }
        _ => return None,
    };
    Some(Rfc3339Parts {
        year,
        month,
        day,
        hour,
        minute,
        second,
        frac_digits,
        tz_offset_secs,
    })
}

/// Parses a strict RFC 3339 / RFC 8949 §3.4.1 date-time byte slice into `(ticks, unit_code, tz_id)`
/// where `unit_code` is `0 = s`, `2 = us`, or `3 = ns`.
#[must_use]
pub fn parse_rfc3339_timestamp64(b: &[u8]) -> Option<(i64, u32, u16)> {
    let p = parse_rfc3339_parts(b, true)?;
    let (mut nanos, mut sc) = (0u32, 100_000_000u32);
    for &c in p.frac_digits {
        nanos += u32::from(c - b'0') * sc;
        sc /= 10;
    }
    if p.second == 60
        && (i64::from(p.hour) * 60 + i64::from(p.minute) - p.tz_offset_secs / 60).rem_euclid(1440)
            != 1439
    {
        return None;
    }
    let (adj_s, adj_ns) = if p.second == 60 {
        (59i64, 999_999_999)
    } else {
        (i64::from(p.second), nanos)
    };
    let sec = i128::from(days_from_civil_i64(p.year, p.month, p.day)) * 86_400
        + i128::from(p.hour) * 3600
        + i128::from(p.minute) * 60
        + i128::from(adj_s)
        - i128::from(p.tz_offset_secs);
    epoch_to_timestamp64(sec, adj_ns)
}

/// Formats Unix epoch days (`Date32`) as ISO-8601 `YYYY-MM-DD` (or `-YYYY-MM-DD`).
#[must_use]
pub fn format_date32_iso(days: i32) -> String {
    let mut out = String::with_capacity(11);
    crate::model::write::format_date32(days, &mut out);
    out
}

/// Formats UTC microseconds since `1970-01-01T00:00:00Z` as `YYYY-MM-DDTHH:MM:SS[.frac]`,
/// stripping trailing fractional zeros.
#[must_use]
pub fn format_timestamp_us_iso(us: i64) -> String {
    let mut out = String::with_capacity(27);
    crate::model::write::format_timestamp_us_sep(us, b'T', &mut out);
    out
}

/// Validates an XML Schema 1.0 `gYear` lexical token (no year `0000`, optional leading `-`, no
/// leading zero on years with more than 4 digits).
#[must_use]
pub fn valid_xsd_year(b: &str) -> bool {
    let d = b.strip_prefix('-').unwrap_or(b);
    d.len() >= 4
        && d.bytes().all(|c| c.is_ascii_digit())
        && !(d.len() > 4 && d.starts_with('0'))
        && !d.bytes().all(|c| c == b'0')
}

/// Strips an optional or required RFC 3339 / XSD timezone suffix and returns `(body, offset_mins)`.
#[must_use]
pub fn strip_tz(s: &str, req: bool, xsd: bool) -> Option<(&str, i32)> {
    let z_strip = if xsd {
        s.strip_suffix('Z')
    } else {
        s.strip_suffix(['Z', 'z'])
    };
    if let Some(r) = z_strip {
        return (!r.is_empty()).then_some((r, 0));
    }
    let (b, n) = (s.as_bytes(), s.len());
    if n >= 6 && matches!(b[n - 6], b'+' | b'-') && b[n - 3] == b':' {
        let (h, m) = (
            parse_ascii_u32(&b[n - 5..n - 3])?,
            parse_ascii_u32(&b[n - 2..])?,
        );
        let sg = if b[n - 6] == b'-' { -1 } else { 1 };
        let ok = if xsd {
            (h < 14 && m <= 59) || (h == 14 && m == 0)
        } else {
            h <= 23 && m <= 59
        };
        return ok.then_some((&s[..n - 6], sg * (h as i32 * 60 + m as i32)));
    }
    (!req).then_some((s, 0))
}

/// Validates an RFC 3339 (`xsd = false`) or XSD 1.0 (`xsd = true`) calendar date string.
#[must_use]
pub fn valid_date(s: &str, xsd: bool) -> bool {
    let b = s.as_bytes();
    let Some(y_end) = b.len().checked_sub(6) else {
        return false;
    };
    if b.get(y_end) != Some(&b'-') || b.get(y_end + 3) != Some(&b'-') {
        return false;
    }
    let ys = &s[..y_end];
    let ok_y = if xsd {
        valid_xsd_year(ys)
    } else {
        ys.len() == 4 && ys.bytes().all(|c| c.is_ascii_digit())
    };
    if !ok_y {
        return false;
    }
    let y_mod400 = ys
        .strip_prefix('-')
        .unwrap_or(ys)
        .bytes()
        .fold(0i64, |a, d| (a * 10 + i64::from(d - b'0')) % 400);
    let y_eff = if ys.starts_with('-') {
        -y_mod400
    } else {
        y_mod400
    };
    matches!(
        (parse_ascii_u32(&b[y_end + 1..y_end + 3]), parse_ascii_u32(&b[y_end + 4..])),
        (Some(m @ 1..=12), Some(d)) if d >= 1 && d <= days_in_month(y_eff, m)
    )
}

/// Validates an ISO-8601 / RFC 3339 time string (`HH:MM:SS[.frac][Z|±HH:MM]`) with an optional
/// timezone suffix (`ss <= 60`).
#[allow(dead_code)]
#[must_use]
pub(crate) fn valid_iso_time(s: &str) -> bool {
    let Some((c, _)) = strip_tz(s, false, false) else {
        return false;
    };
    let (hms, frac) = c.split_once('.').map_or((c, None), |(a, b)| (a, Some(b)));
    let b = hms.as_bytes();
    if frac.is_some_and(|f| f.is_empty() || !f.bytes().all(|x| x.is_ascii_digit()))
        || b.len() != 8
        || b[2] != b':'
        || b[5] != b':'
    {
        return false;
    }
    matches!(
        (
            parse_ascii_u32(&b[0..2]),
            parse_ascii_u32(&b[3..5]),
            parse_ascii_u32(&b[6..8]),
        ),
        (Some(hh), Some(mm), Some(ss)) if hh <= 23 && mm <= 59 && ss <= 60
    )
}

/// Validates an RFC 3339 (`xsd = false`) or XSD 1.0 (`xsd = true`) time string.
#[must_use]
pub fn valid_time(s: &str, xsd: bool) -> bool {
    let Some((c, tz)) = strip_tz(s, !xsd, xsd) else {
        return false;
    };
    let (hms, frac) = c.split_once('.').map_or((c, None), |(a, b)| (a, Some(b)));
    let b = hms.as_bytes();
    if frac.is_some_and(|f| f.is_empty() || !f.bytes().all(|x| x.is_ascii_digit()))
        || b.len() != 8
        || b[2] != b':'
        || b[5] != b':'
    {
        return false;
    }
    let (Some(hh), Some(mm), Some(ss)) = (
        parse_ascii_u32(&b[0..2]),
        parse_ascii_u32(&b[3..5]),
        parse_ascii_u32(&b[6..8]),
    ) else {
        return false;
    };
    (xsd && hh == 24 && mm == 0 && ss == 0 && frac.is_none_or(|f| f.bytes().all(|x| x == b'0')))
        || (hh <= 23
            && mm <= 59
            && ss <= if xsd { 59 } else { 60 }
            && (ss != 60 || ((hh as i32) * 60 + (mm as i32) - tz).rem_euclid(1440) == 1439))
}

/// Validates an RFC 3339 (`xsd = false`) or XSD 1.0 (`xsd = true`) date-time string.
#[must_use]
pub fn valid_date_time(s: &str, xsd: bool) -> bool {
    s.bytes()
        .position(|b| b == b'T' || (!xsd && matches!(b, b't' | b' ')))
        .is_some_and(|p| valid_date(&s[..p], xsd) && valid_time(&s[p + 1..], xsd))
}

/// Validates an RFC 3339 Appendix A (`xsd = false`) or XSD 1.0 (`xsd = true`) ISO-8601 duration.
#[must_use]
pub fn valid_duration(s: &str, xsd: bool) -> bool {
    let Some(r) = (if xsd {
        s.strip_prefix('-').unwrap_or(s)
    } else {
        s
    })
    .strip_prefix('P')
    .filter(|x| !x.is_empty()) else {
        return false;
    };
    let (dp, tp) = r.split_once('T').map_or((r, None), |(d, t)| (d, Some(t)));
    if tp.is_some_and(str::is_empty) {
        return false;
    }
    if !xsd && dp.contains('W') {
        return tp.is_none()
            && dp
                .strip_suffix('W')
                .is_some_and(|n| !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit()));
    }
    let mut seen = false;
    let mut scan = |part: &str, ord: &[u8], frac_s: bool| {
        let (b, mut i, mut last) = (part.as_bytes(), 0, 0);
        while i < b.len() {
            let d = b[i..].iter().take_while(|x| x.is_ascii_digit()).count();
            if d == 0 {
                return false;
            }
            i += d;
            let hf = frac_s && b.get(i) == Some(&b'.');
            if hf {
                let f = b[i + 1..].iter().take_while(|x| x.is_ascii_digit()).count();
                if f == 0 {
                    return false;
                }
                i += 1 + f;
            }
            let Some(p) = b.get(i).and_then(|u| ord.iter().position(|x| x == u)) else {
                return false;
            };
            if p < last || (hf && b[i] != b'S') {
                return false;
            }
            (last, i, seen) = (p + 1, i + 1, true);
        }
        true
    };
    scan(dp, b"YMD", false) && tp.is_none_or(|t| scan(t, b"HMS", true)) && seen
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn civil_and_rfc3339_roundtrip_edges() {
        assert_eq!(days_from_civil_i64(1970, 1, 1), 0);
        assert_eq!(civil_from_days_i64(0), (1970, 1, 1));
        assert_eq!(days_in_month(2000, 2), 29);
        assert_eq!(days_in_month(1900, 2), 28);
        assert_eq!(parse_iso_date32("2024-02-29"), Some(19782));
        assert_eq!(format_date32_iso(19782), "2024-02-29");
        assert_eq!(format_timestamp_us_iso(500_000), "1970-01-01T00:00:00.5");
        assert!(valid_date_time("2026-04-12T15:30:00+02:00", false));
        assert!(valid_duration("P1Y2M3DT4H5M6.5S", false));
        assert!(parse_rfc3339_timestamp64(b"2016-12-31T23:59:60Z").is_some());
        assert!(parse_rfc3339_timestamp64(b"2016-12-31T23:58:60Z").is_none());
    }
}
