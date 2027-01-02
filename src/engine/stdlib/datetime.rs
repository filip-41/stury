//! Zero-dependency `no_std` UTC civil date/time math using Howard Hinnant's proleptic Gregorian
//! calendar algorithms, `strftime`/`strptime`, `extract`, `date_trunc`, `date_add`, `date_diff`,
//! and `INTERVAL` arithmetic.

use alloc::string::String;
use core::fmt::Write as _;

use crate::ir::{BuiltinId, FrameInterval};
use crate::model::columnar::parse_num::{parse_date32_ymd, parse_timestamp64_iso8601};
use crate::model::columnar::{ColumnData, ColumnVector, LogicalType, ScalarValue, TimeUnit};
pub(crate) use crate::model::datetime::days_in_month;
use crate::model::datetime::{
    self, civil_from_days_i64, days_from_civil_i128, is_leap, parse_ascii_u32, parse_tz_offset,
};
use crate::model::value_view::ValueView;

use super::{
    EvalContext, RowState, const_utf8_arg, eval_view_flat_rows, row_state, unbox_view, view_i64,
    view_req_f64, view_req_i64, view_req_str, view_str,
};
use crate::engine::EngineError;
use crate::engine::filter::{ErrorPolicy, EvalErrorCode};

const MICROS_PER_SEC: i64 = 1_000_000;
const MICROS_PER_MIN: i64 = 60 * MICROS_PER_SEC;
const MICROS_PER_HOUR: i64 = 60 * MICROS_PER_MIN;
pub(super) const MICROS_PER_DAY: i64 = 24 * MICROS_PER_HOUR;
pub(super) const TS_US: LogicalType = LogicalType::Timestamp64 {
    unit: TimeUnit::Microsecond,
    tz_id: 0,
};

#[inline]
const fn clamp_i32(d: i128) -> i32 {
    if d > i32::MAX as i128 {
        i32::MAX
    } else if d < i32::MIN as i128 {
        i32::MIN
    } else {
        d as i32
    }
}

/// Checked conversion of `(year, month, day)` to `Date32` (`i32` days since `1970-01-01`).
#[inline]
#[must_use]
const fn checked_days_from_civil_i32(year: i64, month: u32, day: u32) -> Option<i32> {
    let d = days_from_civil_i128(year, month as i64, day as i64);
    if d < i32::MIN as i128 || d > i32::MAX as i128 {
        None
    } else {
        Some(d as i32)
    }
}

/// Howard Hinnant `days_from_civil` in full `i64` range (supports extreme years and month overflow).
#[inline]
#[must_use]
pub(crate) const fn days_from_civil_i64(year: i64, month: i64, day: i64) -> i64 {
    let d = days_from_civil_i128(year, month, day);
    if d > i64::MAX as i128 {
        i64::MAX
    } else if d < i64::MIN as i128 {
        i64::MIN
    } else {
        d as i64
    }
}

/// Howard Hinnant `days_from_civil`: converts `(year, month, day)` into days since `1970-01-01`
/// (saturating to `i32::MIN..=i32::MAX` for out-of-range years).
#[inline]
#[must_use]
pub(crate) const fn days_from_civil(year: i64, month: u32, day: u32) -> i32 {
    clamp_i32(days_from_civil_i128(year, month as i64, day as i64))
}

/// Howard Hinnant `civil_from_days`: converts days since `1970-01-01` into `(year, month, day)`.
#[inline]
#[must_use]
pub(crate) const fn civil_from_days(z: i32) -> (i64, u32, u32) {
    civil_from_days_i64(z as i64)
}

/// Day of week (`0 = Sun ..= 6 = Sat`) from `i64` days since `1970-01-01`.
#[inline]
#[must_use]
pub(crate) const fn weekday_from_days_i64(z: i64) -> u32 {
    (z as i128 + 4).rem_euclid(7) as u32
}

/// Day of week (`0 = Sun ..= 6 = Sat`) from days since `1970-01-01`.
#[inline]
#[must_use]
pub(crate) const fn weekday_from_days(z: i32) -> u32 {
    weekday_from_days_i64(z as i64)
}

/// 1-based day of year (`1..=366`).
#[inline]
#[must_use]
pub(crate) const fn day_of_year(year: i64, month: u32, day: u32) -> u32 {
    const CUM: [u32; 12] = [0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334];
    if month < 1 || month > 12 {
        return 0;
    }
    CUM[(month - 1) as usize] + day + if month > 2 && is_leap(year) { 1 } else { 0 }
}

/// ISO-8601 `(iso_year, iso_week)` (`1..=53`) computed in `i64` without `i32` truncation.
#[must_use]
pub(crate) const fn iso_week_i64(days: i64) -> (i64, u32) {
    let dow = weekday_from_days_i64(days);
    let delta = 4 - if dow == 0 { 7 } else { dow } as i64;
    let thursday = match days.checked_add(delta) {
        Some(t) => t,
        None => days.saturating_add(delta),
    };
    let (ty, tm, td) = civil_from_days_i64(thursday);
    (ty, day_of_year(ty, tm, td).saturating_sub(1) / 7 + 1)
}

/// ISO-8601 week number (`1..=53`).
#[must_use]
pub(crate) const fn iso_week(days: i32) -> u32 {
    iso_week_i64(days as i64).1
}

#[inline]
pub(crate) fn ticks_to_us(ticks: i64, unit: TimeUnit) -> i64 {
    unit.convert_ticks(ticks, TimeUnit::Microsecond)
        .unwrap_or(if ticks < 0 { i64::MIN } else { i64::MAX })
}

#[inline]
fn split_us(us: i64) -> (i32, u32, u32, u32, u32) {
    let (days, rem) = (
        us.div_euclid(MICROS_PER_DAY) as i32,
        us.rem_euclid(MICROS_PER_DAY),
    );
    let (h, rem) = ((rem / MICROS_PER_HOUR) as u32, rem % MICROS_PER_HOUR);
    let (m, rem) = ((rem / MICROS_PER_MIN) as u32, rem % MICROS_PER_MIN);
    (
        days,
        h,
        m,
        (rem / MICROS_PER_SEC) as u32,
        (rem % MICROS_PER_SEC) as u32,
    )
}

#[inline]
fn checked_compose_us_i64(days: i64, h: u32, m: u32, s: u32, micro: u32) -> Option<i64> {
    days.checked_mul(MICROS_PER_DAY)?
        .checked_add(i64::from(h) * MICROS_PER_HOUR)?
        .checked_add(i64::from(m) * MICROS_PER_MIN)?
        .checked_add(i64::from(s) * MICROS_PER_SEC)?
        .checked_add(i64::from(micro))
}

#[inline]
fn write_year4(out: &mut String, y: i64) {
    if y < 0 {
        let _ = write!(out, "-{:04}", y.unsigned_abs());
    } else {
        let _ = write!(out, "{y:04}");
    }
}

#[inline]
pub(super) fn format_iso_timestamp_us(us: i64) -> String {
    let mut out = String::with_capacity(27);
    crate::model::write::format_timestamp_us_sep(us, b' ', &mut out);
    out
}

#[inline]
const fn valid_ymd(y: i64, m: i64, d: i64) -> Option<(u32, u32)> {
    if m >= 1 && m <= 12 && d >= 1 && d <= days_in_month(y, m as u32) as i64 {
        Some((m as u32, d as u32))
    } else {
        None
    }
}

/// Parses ISO-8601 `YYYY-MM-DD` into `Date32` days since `1970-01-01`.
#[must_use]
pub(crate) fn parse_iso_date32(s: &str) -> Option<i32> {
    let s = s.trim();
    parse_date32_ymd(s.as_bytes()).or_else(|| datetime::parse_iso_date32(s))
}

/// Parses ISO-8601 date or timestamp into UTC microseconds since epoch.
#[must_use]
pub(crate) fn parse_iso_timestamp_us(s: &str) -> Option<i64> {
    let s = s.trim();
    parse_timestamp64_iso8601(s.as_bytes(), TimeUnit::Microsecond, false)
        .or_else(|| datetime::parse_iso_timestamp_us(s))
}

/// Adds a [`FrameInterval`] to a UTC microsecond `Timestamp64`.
#[must_use]
pub(crate) fn add_interval_timestamp_us(us: i64, iv: FrameInterval) -> i64 {
    let (days, h, mi, s, micro) = split_us(us);
    let (y, m, d) = civil_from_days(days);
    let tm = y
        .saturating_mul(12)
        .saturating_add(i64::from(m - 1))
        .saturating_add(i64::from(iv.months));
    let (ny, nm) = (tm.div_euclid(12), (tm.rem_euclid(12) + 1) as u32);
    let ndays = days_from_civil(ny, nm, d.min(days_in_month(ny, nm))).saturating_add(iv.days);
    i64::from(ndays)
        .saturating_mul(MICROS_PER_DAY)
        .saturating_add(i64::from(h) * MICROS_PER_HOUR)
        .saturating_add(i64::from(mi) * MICROS_PER_MIN)
        .saturating_add(i64::from(s) * MICROS_PER_SEC)
        .saturating_add(i64::from(micro))
        .saturating_add(iv.nanos / 1_000)
}

fn view_as_us(v: ValueView<'_>) -> Option<i64> {
    match unbox_view(v) {
        ValueView::Date32(d) => i64::from(d).checked_mul(MICROS_PER_DAY),
        ValueView::Timestamp64 { ticks, unit, .. } => Some(ticks_to_us(ticks, unit)),
        ValueView::Utf8(b) => parse_iso_timestamp_us(core::str::from_utf8(b).ok()?),
        _ => None,
    }
}

#[inline]
fn view_req_us(v: ValueView<'_>) -> Result<i64, EvalErrorCode> {
    view_as_us(v).ok_or(EvalErrorCode::TypeMismatch)
}

#[inline]
const fn us_scalar(us: i64, as_date: bool) -> ScalarValue {
    if as_date {
        ScalarValue::Date32(us.div_euclid(MICROS_PER_DAY) as i32)
    } else {
        ScalarValue::Timestamp64 {
            ticks: us,
            tz_id: 0,
            unit: TimeUnit::Microsecond,
        }
    }
}

pub(super) fn try_eval_view(
    b: BuiltinId,
    args: &[ValueView<'_>],
    intervals: &[Option<FrameInterval>],
) -> Result<Option<ScalarValue>, EvalErrorCode> {
    use BuiltinId as B;
    Ok(Some(match b {
        B::ParseDate => ScalarValue::Date32(match unbox_view(args[0]) {
            ValueView::Date32(d) => d,
            ValueView::Timestamp64 { ticks, unit, .. } => {
                ticks_to_us(ticks, unit).div_euclid(MICROS_PER_DAY) as i32
            }
            ValueView::Utf8(bytes) => core::str::from_utf8(bytes)
                .ok()
                .and_then(parse_iso_date32)
                .ok_or(EvalErrorCode::InvalidCast)?,
            _ => return Err(EvalErrorCode::InvalidCast),
        }),
        B::ParseTimestamp => us_scalar(
            view_as_us(args[0]).ok_or(EvalErrorCode::InvalidCast)?,
            false,
        ),
        B::Strftime => ScalarValue::Utf8(format_strftime(
            view_req_us(args[0])?,
            view_req_str(args[1])?,
        )),
        B::Strptime => us_scalar(
            parse_strptime(view_req_str(args[0])?, view_req_str(args[1])?)
                .ok_or(EvalErrorCode::InvalidCast)?,
            false,
        ),
        B::ToTimestamp => {
            let secs = view_req_f64(args[0])?;
            let us = libm::round(secs * 1_000_000.0);
            if !secs.is_finite()
                || !us.is_finite()
                || us < (i64::MIN as f64)
                || us >= (i64::MAX as f64)
            {
                return Err(EvalErrorCode::InvalidCast);
            }
            us_scalar(us as i64, false)
        }
        B::MakeDate => {
            let (y, m, d) = (
                view_req_i64(args[0])?,
                view_req_i64(args[1])?,
                view_req_i64(args[2])?,
            );
            let (mo, day) = valid_ymd(y, m, d).ok_or(EvalErrorCode::InvalidCast)?;
            ScalarValue::Date32(
                checked_days_from_civil_i32(y, mo, day).ok_or(EvalErrorCode::InvalidCast)?,
            )
        }
        B::MakeTimestamp => {
            let (y, m, d, h, mi, sf) = (
                view_req_i64(args[0])?,
                view_req_i64(args[1])?,
                view_req_i64(args[2])?,
                view_req_i64(args[3])?,
                view_req_i64(args[4])?,
                view_req_f64(args[5])?,
            );
            if !sf.is_finite() || !(0.0..60.0).contains(&sf) {
                return Err(EvalErrorCode::InvalidCast);
            }
            let (sec_floor, raw_micro) = (
                libm::floor(sf) as i64,
                libm::round((sf - libm::floor(sf)) * 1_000_000.0) as i64,
            );
            let (micro, carry) = if raw_micro == 1_000_000 {
                (0, 1i64)
            } else {
                (raw_micro, 0i64)
            };
            if valid_ymd(y, m, d).is_none()
                || !(0..=23).contains(&h)
                || !(0..=59).contains(&mi)
                || !(0..=59).contains(&sec_floor)
                || !(0..=999_999).contains(&micro)
            {
                return Err(EvalErrorCode::InvalidCast);
            }
            let days = i64::try_from(days_from_civil_i128(y, m, d))
                .map_err(|_| EvalErrorCode::InvalidCast)?;
            let us =
                checked_compose_us_i64(days, h as u32, mi as u32, sec_floor as u32, micro as u32)
                    .and_then(|u| u.checked_add(carry * MICROS_PER_SEC))
                    .ok_or(EvalErrorCode::InvalidCast)?;
            us_scalar(us, false)
        }
        B::DateDiff => {
            let (unit, ua, ub) = (
                view_req_str(args[0])?,
                view_req_us(args[1])?,
                view_req_us(args[2])?,
            );
            let mut ubuf = [0u8; 16];
            let lower = normalize_unit(unit, &mut ubuf);
            let u = lower.strip_suffix('s').unwrap_or(lower);
            if let Some(scale) = subday_unit_us(u) {
                return Ok(Some(ScalarValue::Int64(
                    ub.div_euclid(scale).saturating_sub(ua.div_euclid(scale)),
                )));
            }
            let (da, db) = (
                ua.div_euclid(MICROS_PER_DAY) as i32,
                ub.div_euclid(MICROS_PER_DAY) as i32,
            );
            let ((ya, ma, _), (yb, mb, _), day_diff) = (
                civil_from_days(da),
                civil_from_days(db),
                i64::from(db) - i64::from(da),
            );
            ScalarValue::Int64(match u {
                "year" => yb.saturating_sub(ya),
                "quarter" => (yb.saturating_mul(4) + i64::from((mb - 1) / 3))
                    .saturating_sub(ya.saturating_mul(4) + i64::from((ma - 1) / 3)),
                "month" => (yb.saturating_mul(12) + i64::from(mb))
                    .saturating_sub(ya.saturating_mul(12) + i64::from(ma)),
                "week" => day_diff / 7,
                "day" => day_diff,
                _ => return Err(EvalErrorCode::TypeMismatch),
            })
        }
        B::Extract => {
            let (part, us) = (view_req_str(args[0])?, view_req_us(args[1])?);
            if part.eq_ignore_ascii_case("epoch") {
                ScalarValue::Float64(us as f64 / 1_000_000.0)
            } else {
                ScalarValue::Int64(extract_date_part(us, part).ok_or(EvalErrorCode::TypeMismatch)?)
            }
        }
        B::DateTrunc => {
            let (part, us) = (view_req_str(args[0])?, view_req_us(args[1])?);
            let mut ubuf = [0u8; 16];
            let u = normalize_unit(part, &mut ubuf);
            let trunc_us = if let Some(scale) =
                subday_unit_us(u).or_else(|| (u == "day").then_some(MICROS_PER_DAY))
            {
                us.checked_sub(us.rem_euclid(scale))
                    .ok_or(EvalErrorCode::Overflow)?
            } else {
                let days = us.div_euclid(MICROS_PER_DAY) as i32;
                let (y, mo, _) = civil_from_days(days);
                let trunc_days = match u {
                    "year" => days_from_civil_i64(y, 1, 1),
                    "quarter" => days_from_civil_i64(y, i64::from(((mo - 1) / 3) * 3 + 1), 1),
                    "month" => days_from_civil_i64(y, i64::from(mo), 1),
                    "week" => {
                        let dow = weekday_from_days(days);
                        i64::from(days) - i64::from(if dow == 0 { 6 } else { dow - 1 })
                    }
                    _ => return Err(EvalErrorCode::TypeMismatch),
                };
                trunc_days
                    .checked_mul(MICROS_PER_DAY)
                    .ok_or(EvalErrorCode::Overflow)?
            };
            us_scalar(
                trunc_us,
                matches!(unbox_view(args[1]), ValueView::Date32(_)),
            )
        }
        B::DateAdd if args.len() == 3 => {
            let iv = interval_from_unit(view_req_str(args[0])?, view_req_i64(args[1])?)
                .ok_or(EvalErrorCode::TypeMismatch)?;
            us_scalar(
                add_interval_timestamp_us(view_req_us(args[2])?, iv),
                matches!(unbox_view(args[2]), ValueView::Date32(_)),
            )
        }
        B::DateAdd | B::IntervalAdd | B::IntervalSub => {
            let raw_iv = intervals.get(1).copied().flatten();
            let as_date = matches!(unbox_view(args[0]), ValueView::Date32(_))
                && raw_iv.is_none_or(|iv| iv.nanos == 0);
            let us = view_req_us(args[0])?;
            let mut iv = raw_iv
                .or_else(|| {
                    args.get(1)
                        .and_then(|&x| view_i64(x))
                        .map(|d| FrameInterval::from_days(clamp_i32(i128::from(d))))
                })
                .ok_or(EvalErrorCode::TypeMismatch)?;
            if b == B::IntervalSub {
                iv = FrameInterval::new(
                    iv.months.saturating_neg(),
                    iv.days.saturating_neg(),
                    iv.nanos.saturating_neg(),
                );
            }
            us_scalar(add_interval_timestamp_us(us, iv), as_date)
        }
        B::TimeBucket => {
            let iv = match intervals.first().copied().flatten() {
                Some(iv) => iv,
                None => FrameInterval::parse_str(view_req_str(args[0])?)
                    .map_err(|_| EvalErrorCode::InvalidCast)?,
            };
            let us = view_req_us(args[1])?;
            let origin_us = args
                .get(2)
                .map(|&v| view_req_us(v))
                .transpose()?
                .unwrap_or(0);
            let bucket_us = compute_time_bucket(iv, us, origin_us)?;
            let origin_is_date_or_absent = args
                .get(2)
                .is_none_or(|&v| matches!(unbox_view(v), ValueView::Date32(_)));
            let as_date = matches!(unbox_view(args[1]), ValueView::Date32(_))
                && origin_is_date_or_absent
                && iv.nanos == 0;
            us_scalar(bucket_us, as_date)
        }
        _ => return Ok(None),
    }))
}

/// Broken-down UTC civil time shared between SQL `strftime`/`strptime` and jq `gmtime`/`strftime`/`strptime`.
#[derive(Clone, Copy)]
pub(crate) struct CivilTm {
    pub year: i64,
    pub month0: i64,
    pub mday: i64,
    pub hour: i64,
    pub min: i64,
    pub sec: f64,
    pub wday: i64,
    pub yday: i64,
    pub micro: u32,
}

#[inline]
pub(crate) fn epoch_i64_to_tm(whole: i64, frac_sec: f64, micro: u32) -> CivilTm {
    let (days, rem) = (whole.div_euclid(86_400), whole.rem_euclid(86_400));
    let (y, m, d) = civil_from_days_i64(days);
    CivilTm {
        year: y,
        month0: i64::from(m) - 1,
        mday: i64::from(d),
        hour: rem / 3600,
        min: (rem % 3600) / 60,
        sec: ((rem % 60) as f64) + frac_sec,
        wday: i64::from(weekday_from_days_i64(days)),
        yday: i64::from(day_of_year(y, m, d)) - 1,
        micro,
    }
}

pub(crate) fn epoch_secs_to_tm(secs: f64) -> CivilTm {
    let whole_f = libm::floor(secs);
    epoch_i64_to_tm(whole_f as i64, secs - whole_f, 0)
}

const LONG_MON: [&str; 12] = [
    "January",
    "February",
    "March",
    "April",
    "May",
    "June",
    "July",
    "August",
    "September",
    "October",
    "November",
    "December",
];
const LONG_DAY: [&str; 7] = [
    "Sunday",
    "Monday",
    "Tuesday",
    "Wednesday",
    "Thursday",
    "Friday",
    "Saturday",
];

pub(crate) fn format_strftime_tm(tm: &CivilTm, fmt: &str, jq_mode: bool) -> String {
    let mut out = String::with_capacity(fmt.len() + 16);
    let (b, mut i) = (fmt.as_bytes(), 0usize);
    let (m0, wd, h) = (
        tm.month0.clamp(0, 11) as usize,
        tm.wday.rem_euclid(7) as usize,
        tm.hour.clamp(0, 23),
    );
    let (h12, sec_i, doy) = (
        if h % 12 == 0 { 12 } else { h % 12 },
        libm::floor(tm.sec) as i64,
        tm.yday + 1,
    );
    let days = days_from_civil_i64(tm.year, (m0 + 1) as i64, tm.mday.clamp(1, 31));

    while i < b.len() {
        if b[i] != b'%' {
            let ch = fmt[i..].chars().next().unwrap();
            out.push(ch);
            i += ch.len_utf8();
            continue;
        }
        let pct_start = i;
        i += 1;
        let (mut no_pad, mut space_pad, mut zero_pad, mut upper, mut swap_case) =
            (false, false, false, false, false);
        let mut width: Option<usize> = None;
        if jq_mode {
            while i < b.len() {
                match b[i] {
                    b'-' => no_pad = true,
                    b'_' => space_pad = true,
                    b'0' => zero_pad = true,
                    b'^' => upper = true,
                    b'#' => swap_case = true,
                    _ => break,
                }
                i += 1;
            }
            while i < b.len() && b[i].is_ascii_digit() {
                width = Some((width.unwrap_or(0) * 10 + usize::from(b[i] - b'0')).min(64));
                i += 1;
            }
        }
        if i >= b.len() {
            out.push_str(&fmt[pct_start..]);
            break;
        }
        let spec_ch = fmt[i..].chars().next().unwrap();
        i += spec_ch.len_utf8();
        if !spec_ch.is_ascii() {
            out.push_str(&fmt[pct_start..i]);
            continue;
        }
        let spec = spec_ch as u8;
        let piece_start = out.len();
        let pad_num = |buf: &mut String, val: i64, def_w: usize, def_pad: char| {
            let w = width.unwrap_or(def_w);
            let pad = if zero_pad {
                '0'
            } else if space_pad {
                ' '
            } else {
                def_pad
            };
            let _ = if no_pad && width.is_none() {
                write!(buf, "{val}")
            } else if pad == '0' && val < 0 {
                write!(buf, "-{:0w$}", val.unsigned_abs())
            } else if pad == '0' {
                write!(buf, "{val:0w$}")
            } else {
                write!(buf, "{val:w$}")
            };
        };
        let ampm_u = if h < 12 { "AM" } else { "PM" };
        if let Some((val, w, pad)) = match spec {
            b'Y' => Some((tm.year, 4, '0')),
            b'y' => Some((tm.year.rem_euclid(100), 2, '0')),
            b'C' => Some((tm.year.div_euclid(100), 2, '0')),
            b'm' => Some(((m0 + 1) as i64, 2, '0')),
            b'd' => Some((tm.mday, 2, '0')),
            b'e' => Some((tm.mday, 2, ' ')),
            b'H' => Some((h, 2, '0')),
            b'k' => Some((h, 2, ' ')),
            b'I' => Some((h12, 2, '0')),
            b'l' => Some((h12, 2, ' ')),
            b'M' => Some((tm.min, 2, '0')),
            b'S' => Some((sec_i, 2, '0')),
            b'f' if !jq_mode => Some((i64::from(tm.micro), 6, '0')),
            b'j' => Some((doy, 3, '0')),
            b'w' => Some((wd as i64, 1, '0')),
            b'u' => Some((if wd == 0 { 7 } else { wd as i64 }, 1, '0')),
            b'V' => Some((i64::from(iso_week_i64(days).1), 2, '0')),
            b'U' => Some((((doy + 6 - wd as i64) / 7).max(0), 2, '0')),
            b'W' => Some((
                ((doy + 6 - if wd == 0 { 6 } else { wd as i64 - 1 }) / 7).max(0),
                2,
                '0',
            )),
            b'G' => Some((iso_week_i64(days).0, 4, '0')),
            b'g' => Some((iso_week_i64(days).0.rem_euclid(100), 2, '0')),
            _ => None,
        } {
            pad_num(&mut out, val, w, pad);
        } else if let Some(lit) = match spec {
            b'a' => Some(&LONG_DAY[wd][..3]),
            b'A' => Some(LONG_DAY[wd]),
            b'b' | b'h' => Some(&LONG_MON[m0][..3]),
            b'B' => Some(LONG_MON[m0]),
            b'p' => Some(ampm_u),
            b'P' => Some(if h < 12 { "am" } else { "pm" }),
            b'z' => Some("+0000"),
            b'Z' => Some("UTC"),
            b'n' => Some("\n"),
            b't' => Some("\t"),
            b'%' => Some("%"),
            _ => None,
        } {
            out.push_str(lit);
        } else {
            let _ = match spec {
                b'F' => {
                    write_year4(&mut out, tm.year);
                    write!(out, "-{:02}-{:02}", m0 + 1, tm.mday)
                }
                b'D' | b'x' => write!(
                    out,
                    "{:02}/{:02}/{:02}",
                    m0 + 1,
                    tm.mday,
                    tm.year.rem_euclid(100)
                ),
                b'T' | b'X' => write!(out, "{h:02}:{:02}:{sec_i:02}", tm.min),
                b'R' => write!(out, "{h:02}:{:02}", tm.min),
                b'r' => write!(out, "{h12:02}:{:02}:{sec_i:02} {ampm_u}", tm.min),
                b'c' => {
                    let _ = write!(
                        out,
                        "{} {} {:2} {h:02}:{:02}:{sec_i:02} ",
                        &LONG_DAY[wd][..3],
                        &LONG_MON[m0][..3],
                        tm.mday,
                        tm.min
                    );
                    write_year4(&mut out, tm.year);
                    Ok(())
                }
                b's' => {
                    let epoch = i128::from(days_from_civil_i64(tm.year, tm.month0 + 1, tm.mday))
                        * 86_400
                        + i128::from(h) * 3600
                        + i128::from(tm.min) * 60
                        + i128::from(sec_i);
                    write!(out, "{epoch}")
                }
                _ => {
                    out.push_str(&fmt[pct_start..i]);
                    continue;
                }
            };
        }
        if upper {
            out[piece_start..].make_ascii_uppercase();
        } else if swap_case {
            if matches!(spec, b'p' | b'Z') {
                out[piece_start..].make_ascii_lowercase();
            } else {
                out[piece_start..].make_ascii_uppercase();
            }
        }
    }
    out
}

fn format_strftime(us: i64, fmt: &str) -> String {
    let tm = epoch_i64_to_tm(
        us.div_euclid(MICROS_PER_SEC),
        0.0,
        us.rem_euclid(MICROS_PER_SEC) as u32,
    );
    format_strftime_tm(&tm, fmt, false)
}

pub(crate) fn parse_digits_i64(s: &str, max: usize) -> Option<(i64, usize)> {
    let b = s.as_bytes();
    let n = b
        .iter()
        .take(max)
        .take_while(|c| c.is_ascii_digit())
        .count();
    parse_ascii_u32(&b[..n]).map(|v| (i64::from(v), n))
}

fn match_cal_name(rest: &str, names: &[&str], short: bool, long: bool) -> Option<(usize, usize)> {
    for (idx, &lg) in names.iter().enumerate() {
        for (ok, cand) in [(long, lg), (short, &lg[..3])] {
            if ok
                && rest
                    .get(..cand.len())
                    .is_some_and(|s| s.eq_ignore_ascii_case(cand))
            {
                return Some((idx, cand.len()));
            }
        }
    }
    None
}

fn parse_triplet(
    input: &str,
    ii: &mut usize,
    sep: char,
    specs: [(usize, i64, i64); 3],
) -> Option<[i64; 3]> {
    let (mut out, mut pos) = ([0; 3], *ii);
    for (k, (w, lo, hi)) in specs.into_iter().enumerate() {
        if k > 0 {
            input.get(pos..)?.strip_prefix(sep)?;
            pos += 1;
        }
        out[k] = parse_ranged_i64(input, &mut pos, w, lo, hi, false)?;
    }
    *ii = pos;
    Some(out)
}

fn parse_ranged_i64(
    input: &str,
    ii: &mut usize,
    max: usize,
    lo: i64,
    hi: i64,
    trim_sp: bool,
) -> Option<i64> {
    if trim_sp {
        while input.as_bytes().get(*ii) == Some(&b' ') {
            *ii += 1;
        }
    }
    let (v, n) = parse_digits_i64(&input[*ii..], max)?;
    (lo..=hi).contains(&v).then(|| {
        *ii += n;
        v
    })
}

pub(crate) fn parse_strptime_tm(input: &str, fmt: &str, jq_mode: bool) -> Option<CivilTm> {
    let (mut year, mut month0, mut mday, mut hour, mut min, mut sec, mut micro) = (
        if jq_mode { 1900i64 } else { 1970i64 },
        0i64,
        i64::from(!jq_mode),
        0i64,
        0i64,
        0i64,
        0u32,
    );
    let max_sec = if jq_mode { 60 } else { 59 };
    let (mut hour12, mut am_pm, mut doy_set, mut tz_sec, mut epoch) =
        (false, None, None, 0i64, None);
    let (fb, mut fi, mut ii) = (fmt.as_bytes(), 0usize, 0usize);

    while fi < fb.len() {
        if jq_mode && fb[fi].is_ascii_whitespace() {
            while fi < fb.len() && fb[fi].is_ascii_whitespace() {
                fi += 1;
            }
            while ii < input.len() && input.as_bytes()[ii].is_ascii_whitespace() {
                ii += 1;
            }
            continue;
        }
        if fb[fi] == b'%' && fi + 1 < fb.len() {
            let rest = &input[ii..];
            match fb[fi + 1] {
                b'Y' => {
                    let neg = jq_mode && rest.starts_with('-');
                    let (v, n) = parse_digits_i64(if neg { &rest[1..] } else { rest }, 4)?;
                    year = if neg { -v } else { v };
                    ii += n + usize::from(neg);
                }
                b'y' => {
                    let (v, n) = parse_digits_i64(rest, 2)?;
                    year = if v >= 69 { 1900 + v } else { 2000 + v };
                    ii += n;
                }
                b'm' => month0 = parse_ranged_i64(input, &mut ii, 2, 1, 12, false)? - 1,
                b'b' | b'B' | b'h' => {
                    let (sh, lg) = (jq_mode || fb[fi + 1] != b'B', jq_mode || fb[fi + 1] != b'b');
                    let (m, n) = match_cal_name(rest, &LONG_MON, sh, lg)?;
                    month0 = m as i64;
                    ii += n;
                }
                b'a' | b'A' if jq_mode => ii += match_cal_name(rest, &LONG_DAY, true, true)?.1,
                b'd' | b'e' => mday = parse_ranged_i64(input, &mut ii, 2, 1, 31, true)?,
                b'H' | b'k' => {
                    (hour, hour12) = (parse_ranged_i64(input, &mut ii, 2, 0, 23, true)?, false)
                }
                b'I' | b'l' => {
                    (hour, hour12) = (parse_ranged_i64(input, &mut ii, 2, 1, 12, true)?, true)
                }
                b'p' | b'P' => {
                    let tok = rest.get(..2)?;
                    am_pm = Some(if tok.eq_ignore_ascii_case("am") {
                        false
                    } else if tok.eq_ignore_ascii_case("pm") {
                        true
                    } else {
                        return None;
                    });
                    ii += 2;
                }
                b'M' => min = parse_ranged_i64(input, &mut ii, 2, 0, 59, false)?,
                b'S' => sec = parse_ranged_i64(input, &mut ii, 2, 0, max_sec, false)?,
                b'f' if !jq_mode => {
                    let (v, n) = parse_digits_i64(rest, 6)?;
                    micro = u32::try_from(v)
                        .ok()?
                        .checked_mul(10u32.pow((6 - n) as u32))?;
                    ii += n;
                }
                b's' if !jq_mode => {
                    let (neg, r2) = rest.strip_prefix('-').map_or((false, rest), |r| (true, r));
                    let n = r2.bytes().take_while(u8::is_ascii_digit).count();
                    let val: i64 = (n > 0).then(|| r2[..n].parse().ok())??;
                    epoch = Some(if neg { val.checked_neg()? } else { val });
                    ii += n + usize::from(neg);
                }
                b'j' => doy_set = Some(parse_ranged_i64(input, &mut ii, 3, 1, 366, false)?),
                b'F' => {
                    let [y, m, d] = parse_triplet(
                        input,
                        &mut ii,
                        '-',
                        [(4, 0, i64::MAX), (2, 1, 12), (2, 1, 31)],
                    )?;
                    (year, month0, mday) = (y, m - 1, d);
                }
                b'T' => {
                    let [h, m, s] = parse_triplet(
                        input,
                        &mut ii,
                        ':',
                        [(2, 0, 23), (2, 0, 59), (2, 0, max_sec)],
                    )?;
                    (hour, min, sec, hour12) = (h, m, s, false);
                }
                b'z' => {
                    let (tz, used) = parse_tz_offset(rest, !jq_mode)?;
                    tz_sec = tz;
                    ii += used;
                }
                b'Z' => {
                    let n = rest.bytes().take_while(u8::is_ascii_alphabetic).count();
                    if jq_mode && n == 0 {
                        return None;
                    }
                    ii += n;
                }
                b'%' => {
                    rest.strip_prefix('%')?;
                    ii += 1;
                }
                _ => return None,
            }
            fi += 2;
        } else {
            let (fch, ich) = (fmt[fi..].chars().next()?, input[ii..].chars().next()?);
            if fch != ich {
                return None;
            }
            fi += fch.len_utf8();
            ii += ich.len_utf8();
        }
    }
    if ii != input.len() {
        return None;
    }
    if let Some(es) = epoch {
        return Some(epoch_i64_to_tm(es, 0.0, micro));
    }
    if let Some(is_pm) = am_pm
        && (hour12 || !jq_mode)
    {
        if is_pm && hour < 12 {
            hour += 12;
        } else if !is_pm && hour == 12 {
            hour = 0;
        }
    }
    if let Some(doy) = doy_set {
        let max_doy = if is_leap(year) { 366 } else { 365 };
        if !jq_mode && doy > max_doy {
            return None;
        }
        let (y2, m2, d2) = civil_from_days_i64(days_from_civil_i64(year, 1, 1) + doy - 1);
        (year, month0, mday) = (y2, i64::from(m2) - 1, i64::from(d2));
    }
    if !jq_mode
        && (valid_ymd(year, month0 + 1, mday).is_none()
            || !(0..=23).contains(&hour)
            || !(0..=59).contains(&min)
            || !(0..=59).contains(&sec))
    {
        return None;
    }
    let days = days_from_civil_i64(year, month0 + 1, mday);
    if tz_sec != 0 {
        let adj = days
            .saturating_mul(86_400)
            .saturating_add(hour * 3600 + min * 60 + sec - tz_sec);
        return Some(epoch_i64_to_tm(adj, 0.0, micro));
    }
    let wday = if jq_mode && year == 1900 && month0 == 0 && mday == 0 {
        6
    } else {
        i64::from(weekday_from_days_i64(days))
    };
    let yday = if mday <= 0 {
        -1
    } else {
        i64::from(day_of_year(year, (month0 + 1) as u32, mday as u32)) - 1
    };
    Some(CivilTm {
        year,
        month0,
        mday,
        hour,
        min,
        sec: sec as f64,
        wday,
        yday,
        micro,
    })
}

fn parse_strptime(input: &str, fmt: &str) -> Option<i64> {
    let tm = parse_strptime_tm(input, fmt, false)?;
    checked_compose_us_i64(
        days_from_civil_i64(tm.year, tm.month0 + 1, tm.mday),
        tm.hour as u32,
        tm.min as u32,
        tm.sec as u32,
        tm.micro,
    )
}

/// Extracts a calendar or epoch component (`year`, `month`, `day`, `hour`, `minute`, `second`,
/// `millisecond`, `microsecond`, `dow`/`dayofweek`/`weekday`, `isodow`, `doy`/`dayofyear`,
/// `quarter`, `week`, `epoch`, `decade`, `century`, `millennium`) from Unix epoch microseconds.
pub(crate) fn extract_date_part(us: i64, unit: &str) -> Option<i64> {
    let (days, h, mi, s, micro) = split_us(us);
    extract_date_part_from_parts(days, h, mi, s, micro, unit)
}

/// Extracts a calendar or epoch component from pre-split Unix days and time-of-day parts without
/// multiplying days into microseconds (avoiding overflow across the full `Date32` range).
#[inline]
fn normalize_unit<'a>(unit: &str, buf: &'a mut [u8; 16]) -> &'a str {
    let bytes = unit.as_bytes();
    if bytes.len() > buf.len() || !bytes.is_ascii() {
        return "";
    }
    for (dst, &b) in buf[..bytes.len()].iter_mut().zip(bytes) {
        *dst = b.to_ascii_lowercase();
    }
    // Safe: verified `bytes.is_ascii()` and `to_ascii_lowercase()` preserves ASCII.
    core::str::from_utf8(&buf[..bytes.len()]).unwrap_or("")
}

pub(crate) fn extract_date_part_from_parts(
    days: i32,
    h: u32,
    mi: u32,
    s: u32,
    micro: u32,
    unit: &str,
) -> Option<i64> {
    let (dow, (y, mo, d)) = (weekday_from_days(days), civil_from_days(days));
    let mut ubuf = [0u8; 16];
    Some(match normalize_unit(unit, &mut ubuf) {
        "year" | "years" => y,
        "month" | "months" => i64::from(mo),
        "day" | "days" => i64::from(d),
        "hour" | "hours" => i64::from(h),
        "minute" | "minutes" => i64::from(mi),
        "second" | "seconds" => i64::from(s),
        "millisecond" | "milliseconds" => i64::from(s) * 1000 + i64::from(micro / 1000),
        "microsecond" | "microseconds" => i64::from(s) * 1_000_000 + i64::from(micro),
        "dow" | "dayofweek" | "weekday" => i64::from(dow),
        "isodow" => i64::from(if dow == 0 { 7 } else { dow }),
        "doy" | "dayofyear" => i64::from(day_of_year(y, mo, d)),
        "quarter" => i64::from((mo - 1) / 3 + 1),
        "week" => i64::from(iso_week(days)),
        "epoch" => {
            i64::from(days) * 86_400 + i64::from(h) * 3_600 + i64::from(mi) * 60 + i64::from(s)
        }
        "decade" => y / 10,
        "century" => (y - 1).div_euclid(100) + 1,
        "millennium" => (y - 1).div_euclid(1000) + 1,
        _ => return None,
    })
}

pub(super) fn eval_extract(
    args: &[ColumnVector<'_>],
    ctx: &EvalContext<'_>,
    policy: &mut ErrorPolicy<'_>,
) -> Result<ColumnVector<'static>, EngineError> {
    let d0 = args[0].decode();
    let is_epoch = (0..ctx.row_count).any(|r| row_state(&args[0], r) == RowState::Valid)
        && (0..ctx.row_count).all(|r| {
            row_state(&args[0], r) != RowState::Valid
                || d0
                    .row_view(r)
                    .and_then(view_str)
                    .is_some_and(|s| s.eq_ignore_ascii_case("epoch"))
        });
    if is_epoch {
        return eval_view_flat_rows(
            args,
            ctx,
            policy,
            LogicalType::Float64,
            ColumnData::FlatF64,
            |v| Ok(view_req_us(v[1])? as f64 / 1_000_000.0),
        );
    }
    eval_view_flat_rows(
        args,
        ctx,
        policy,
        LogicalType::Int64,
        ColumnData::FlatI64,
        |v| {
            extract_date_part(view_req_us(v[1])?, view_req_str(v[0])?)
                .ok_or(EvalErrorCode::TypeMismatch)
        },
    )
}

#[inline]
fn subday_unit_us(unit: &str) -> Option<i64> {
    match unit {
        "hour" => Some(MICROS_PER_HOUR),
        "minute" => Some(MICROS_PER_MIN),
        "second" => Some(MICROS_PER_SEC),
        "millisecond" => Some(1_000),
        "microsecond" => Some(1),
        _ => None,
    }
}

fn interval_from_unit(unit: &str, cnt: i64) -> Option<FrameInterval> {
    let mut ubuf = [0u8; 16];
    let lower = normalize_unit(unit, &mut ubuf);
    let u = lower.strip_suffix('s').unwrap_or(lower);
    if let Some(scale) = subday_unit_us(u) {
        return Some(FrameInterval::from_nanos(cnt.saturating_mul(scale * 1_000)));
    }
    Some(match u {
        "year" => FrameInterval::from_months(clamp_i32(i128::from(cnt.saturating_mul(12)))),
        "quarter" => FrameInterval::from_months(clamp_i32(i128::from(cnt.saturating_mul(3)))),
        "month" => FrameInterval::from_months(clamp_i32(i128::from(cnt))),
        "week" => FrameInterval::from_days(clamp_i32(i128::from(cnt.saturating_mul(7)))),
        "day" => FrameInterval::from_days(clamp_i32(i128::from(cnt))),
        "nanosecond" => FrameInterval::from_nanos(cnt),
        _ => return None,
    })
}

fn validate_time_bucket_interval(iv: FrameInterval) -> Result<(), &'static str> {
    if iv.is_negative() || (iv.months == 0 && iv.days == 0 && iv.nanos == 0) {
        return Err("time_bucket interval must be positive");
    }
    if iv.nanos % 1_000 != 0 {
        return Err("time_bucket interval cannot have sub-microsecond precision");
    }
    Ok(())
}

fn compute_time_bucket(iv: FrameInterval, us: i64, origin_us: i64) -> Result<i64, EvalErrorCode> {
    if validate_time_bucket_interval(iv).is_err() {
        return Err(EvalErrorCode::InvalidCast);
    }
    if iv.months > 0 {
        if iv.days != 0 || iv.nanos != 0 {
            return Err(EvalErrorCode::InvalidCast);
        }
        let step_m = i64::from(iv.months);
        let (ts_days, _, _, _, _) = split_us(us);
        let (orig_days, oh, omi, os, omicro) = split_us(origin_us);
        let (ty, tm, _) = civil_from_days(ts_days);
        let (oy, om, od) = civil_from_days(orig_days);
        let ts_m = ty * 12 + i64::from(tm - 1);
        let orig_m = oy * 12 + i64::from(om - 1);
        let mut bucket_m = orig_m + (ts_m - orig_m).div_euclid(step_m) * step_m;
        let to_us = |bm: i64| -> Result<i64, EvalErrorCode> {
            let by = bm.div_euclid(12);
            let bmo = (bm.rem_euclid(12) + 1) as u32;
            let bd = od.min(days_in_month(by, bmo));
            let days = i64::try_from(days_from_civil_i128(by, i64::from(bmo), i64::from(bd)))
                .map_err(|_| EvalErrorCode::Overflow)?;
            checked_compose_us_i64(days, oh, omi, os, omicro).ok_or(EvalErrorCode::Overflow)
        };
        let mut out = to_us(bucket_m)?;
        if out > us {
            bucket_m -= step_m;
            out = to_us(bucket_m)?;
        }
        return Ok(out);
    }
    let step_us = i128::from(iv.days) * i128::from(MICROS_PER_DAY) + i128::from(iv.nanos / 1_000);
    if step_us <= 0 {
        return Err(EvalErrorCode::InvalidCast);
    }
    let diff = i128::from(us) - i128::from(origin_us);
    let bucket = i128::from(origin_us) + diff.div_euclid(step_us) * step_us;
    i64::try_from(bucket).map_err(|_| EvalErrorCode::Overflow)
}

pub(super) fn eval_time_bucket(
    args: &[ColumnVector<'_>],
    ctx: &EvalContext<'_>,
    policy: &mut ErrorPolicy<'_>,
) -> Result<ColumnVector<'static>, EngineError> {
    let fail_fast = matches!(policy, ErrorPolicy::FailFast);
    let iv_from_ctx = ctx.intervals.first().copied().flatten();
    let const_iv = if let Some(iv) = iv_from_ctx {
        if fail_fast {
            validate_time_bucket_interval(iv).map_err(EngineError::InvalidPlan)?;
        }
        Some(iv)
    } else if let Some(s) = const_utf8_arg(args, ctx, 0) {
        match FrameInterval::parse_str(s) {
            Ok(iv) => {
                if fail_fast {
                    validate_time_bucket_interval(iv).map_err(EngineError::InvalidPlan)?;
                }
                Some(iv)
            }
            Err(msg) if fail_fast => return Err(EngineError::InvalidPlan(msg)),
            Err(_) => None,
        }
    } else {
        None
    };
    let origin_is_date_or_absent = args
        .get(2)
        .is_none_or(|c| *c.logical_type.unwrap_dict() == LogicalType::Date32);
    let as_date = const_iv.is_some_and(|iv| iv.nanos == 0)
        && *args[1].logical_type.unwrap_dict() == LogicalType::Date32
        && origin_is_date_or_absent;
    if let Some(iv) = const_iv {
        let (valid_args, valid_errs, ts_idx) = if iv_from_ctx.is_some() {
            (
                &args[1..],
                if ctx.arg_errors.len() > 1 {
                    &ctx.arg_errors[1..]
                } else {
                    &[][..]
                },
                0usize,
            )
        } else {
            (args, ctx.arg_errors, 1usize)
        };
        let sub_ctx = EvalContext {
            dialect: ctx.dialect,
            row_count: ctx.row_count,
            arg_errors: valid_errs,
            intervals: ctx.intervals,
        };
        let eval_fn = |v: &[ValueView<'_>]| {
            let us = view_req_us(v[ts_idx])?;
            let origin_us = v
                .get(ts_idx + 1)
                .map(|&o| view_req_us(o))
                .transpose()?
                .unwrap_or(0);
            let b = compute_time_bucket(iv, us, origin_us)?;
            Ok(if as_date {
                b.div_euclid(MICROS_PER_DAY)
            } else {
                b
            })
        };
        if as_date {
            return eval_view_flat_rows(
                valid_args,
                &sub_ctx,
                policy,
                LogicalType::Date32,
                ColumnData::FlatI32,
                |v| i32::try_from(eval_fn(v)?).map_err(|_| EvalErrorCode::Overflow),
            );
        }
        return eval_view_flat_rows(
            valid_args,
            &sub_ctx,
            policy,
            TS_US,
            ColumnData::FlatI64,
            eval_fn,
        );
    }
    eval_view_flat_rows(args, ctx, policy, TS_US, ColumnData::FlatI64, |v| {
        let iv = FrameInterval::parse_str(view_req_str(v[0])?)
            .map_err(|_| EvalErrorCode::InvalidCast)?;
        let us = view_req_us(v[1])?;
        let origin_us = v.get(2).map(|&o| view_req_us(o)).transpose()?.unwrap_or(0);
        compute_time_bucket(iv, us, origin_us)
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::stdlib::dispatch_builtin;
    use crate::ir::EvalDialect;

    #[test]
    fn strftime_utf8_and_extreme_year_overflow_safety() {
        assert_eq!(format_strftime(0, "%Y-%é-%m"), "1970-%é-01");
        assert_eq!(format_strftime(0, "%🦀"), "%🦀");
        assert!(parse_iso_date32("999999999-01-01").is_none());
        assert!(parse_iso_timestamp_us("300000-01-01 00:00:00").is_none());
        assert_eq!(days_from_civil(i64::MIN, 1, 1), i32::MIN);
        assert_eq!(days_from_civil(i64::MAX, 1, 1), i32::MAX);
        assert!(iso_week(i32::MIN) >= 1 && iso_week(i32::MAX) <= 53);

        // `make_date(i64::MIN, 1, 1)` returns clean InvalidCast (no debug panic or truncation).
        let args = [
            ColumnVector::new(
                LogicalType::Int64,
                ColumnData::FlatI64(alloc::vec![i64::MIN]),
            ),
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(alloc::vec![1])),
            ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(alloc::vec![1])),
        ];
        let ctx = EvalContext {
            dialect: EvalDialect::Sql3vl,
            row_count: 1,
            arg_errors: &[],
            intervals: &[],
        };
        let mut pol = ErrorPolicy::FailFast;
        assert!(dispatch_builtin(BuiltinId::MakeDate, &args, &ctx, &mut pol).is_err());

        // `view_as_us` on extreme Date32 does not overflow i64.
        let extreme_date = ColumnVector::new(
            LogicalType::Date32,
            ColumnData::FlatI32(alloc::vec![i32::MAX]),
        );
        assert!(view_as_us(extreme_date.row_view(0).unwrap()).is_none());
    }

    #[test]
    fn parse_tz_offset_utf8_and_strict_digits() {
        assert!(parse_iso_timestamp_us("2024-01-01T00:00:00+🦀").is_none());
        assert!(parse_iso_timestamp_us("2024-01-01T00:00:00+00:🦀").is_none());
        assert!(parse_iso_timestamp_us("2024-01-01T00:00:00+1a:2b").is_none());
        assert!(parse_strptime_tm("+🦀", "%z", false).is_none());
        assert!(parse_strptime_tm("+00:🦀", "%z", false).is_none());
        assert!(parse_strptime_tm("+1a:2b", "%z", false).is_none());
        assert!(parse_iso_timestamp_us("2024-01-01T00:00:00+02:30").is_some());
        assert!(parse_iso_timestamp_us("2024-01-01T00:00:00+0230").is_some());
        assert!(parse_iso_timestamp_us("2024-01-01T00:00:00+02").is_some());
    }

    #[test]
    fn epoch_i64_precision_bce_year_and_dynamic_extract() {
        // Beyond 2^53 seconds: integer conversion preserves exact odd second.
        let big_epoch = (1i64 << 54) + 1;
        let tm = parse_strptime_tm(&alloc::format!("{big_epoch}"), "%s", false).unwrap();
        assert_eq!(tm.sec as i64, big_epoch.rem_euclid(60));

        // BCE year -1 formats with 4 digits after minus sign.
        let bce_days = days_from_civil(-1, 1, 1);
        let bce_us = i64::from(bce_days) * MICROS_PER_DAY;
        assert_eq!(format_iso_timestamp_us(bce_us), "-0001-01-01 00:00:00");
        assert_eq!(format_strftime(bce_us, "%Y %F"), "-0001 -0001-01-01");

        // Dynamic part column mixing "epoch" and "year" evaluates each row's part.
        let part_col = ColumnVector::new(
            LogicalType::Utf8,
            ColumnData::StringView {
                views: alloc::vec![
                    crate::model::columnar::StringView::new_inline(b"epoch"),
                    crate::model::columnar::StringView::new_inline(b"year"),
                ],
                buffers: crate::model::columnar::BufferBackingList::Empty,
            },
        );
        let ts_col = ColumnVector::new(TS_US, ColumnData::FlatI64(alloc::vec![0, 0]));
        let ctx = EvalContext {
            dialect: EvalDialect::Sql3vl,
            row_count: 2,
            arg_errors: &[],
            intervals: &[],
        };
        let mut pol = ErrorPolicy::FailFast;
        let out = eval_extract(&[part_col, ts_col], &ctx, &mut pol).unwrap();
        let ColumnData::FlatI64(vals) = out.data else {
            panic!("expected FlatI64 for mixed dynamic part column");
        };
        assert_eq!(vals, [0, 1970]);
    }

    #[test]
    fn time_bucket_rejects_sub_microsecond_and_honors_capture_policy() {
        use crate::engine::filter::ErrorMask;

        let ts_col = ColumnVector::new(
            TS_US,
            ColumnData::FlatI64(alloc::vec![1_704_067_200_000_000]),
        );
        let sub_us = ColumnVector::new(
            LogicalType::Utf8,
            ColumnData::Constant {
                value: ScalarValue::Utf8(String::from("1 second 500 nanoseconds")),
                len: 1,
            },
        );
        let ctx = EvalContext {
            dialect: EvalDialect::Sql3vl,
            row_count: 1,
            arg_errors: &[],
            intervals: &[],
        };
        let mut ff = ErrorPolicy::FailFast;
        assert!(eval_time_bucket(&[sub_us.clone(), ts_col.clone()], &ctx, &mut ff).is_err());

        let mut cap_err = ErrorMask::new(1);
        let mut cap = ErrorPolicy::Capture(&mut cap_err);
        let out = eval_time_bucket(&[sub_us, ts_col], &ctx, &mut cap).unwrap();
        assert_eq!(out.slice_row_typed_scalar(0), ScalarValue::Null);
        assert_eq!(cap_err.code_at(0), Some(EvalErrorCode::InvalidCast));
    }
}
