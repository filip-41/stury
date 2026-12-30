//! Privacy-aware `SynthProfile` codec backed by `UltraLogLog`, `DdSketch`, and `PathStatsSnapshot`
//! (`#![no_std] + alloc`, `#![forbid(unsafe_code)]`).
//!
//! By default, `--emit-sketch` exports ONLY `DdSketch` bins, `UltraLogLog` registers, and min/max
//! bounds — omitting raw `FlatKll<f64>` samples and `str_top_k` strings unless explicitly opted in.

#![forbid(unsafe_code)]

use alloc::collections::BTreeMap;
use alloc::format;
use alloc::string::String;
use alloc::vec::Vec;

use crate::model::sketches::{DdSketch, UltraLogLog};
use crate::ops::schema::{PathStatsSnapshot, SchemaInferrer, StringFormat};

const MAGIC: &[u8; 4] = b"STSP";
const VERSION: u16 = 1;
const MAX_PATHS: usize = 16_384;
const MAX_PATH_BYTES: usize = 1_024;
const MAX_SKETCH_BYTES: usize = 256 * 1024;
const MAX_KLL_LEVELS: usize = 64;
const MAX_KLL_SAMPLES_PER_LEVEL: usize = 4_096;
const MAX_CATEGORIES: usize = 1_024;
const MAX_PROPS: usize = 1_024;

/// Exported privacy-aware distribution profile for a single canonical path.
#[derive(Debug, Clone)]
pub struct PathProfile {
    /// Canonical path string (`""`, `"/a/b"`, `"/items/*"`).
    pub path: String,
    /// Total observed values at this path.
    pub total_count: u64,
    /// Per-JSON-kind observation counts: `[null, bool, int, float, string, array, object]`.
    pub type_counts: [u64; 7],
    /// Exact integer `(min, max)` bounds.
    pub int_bounds: Option<(i128, i128)>,
    /// Numeric `(min, max)` bounds.
    pub num_bounds: Option<(f64, f64)>,
    /// Observed `(min, max)` string character lengths.
    pub str_len_bounds: Option<(u32, u32)>,
    /// Embedded string cardinality sketch.
    pub str_ull_bytes: Vec<u8>,
    /// Embedded numeric quantile sketch (bins only, no raw samples).
    pub dd_sketch_bytes: Option<Vec<u8>>,
    /// Raw KLL samples — `None` unless `--include-kll` was opted in.
    pub kll_samples: Option<Vec<Vec<f64>>>,
    /// Category string frequencies — `None` unless `--include-categories` was opted in.
    pub categories: Option<BTreeMap<String, u64>>,
    /// Detected RFC string format names.
    pub detected_formats: Vec<StringFormat>,
    /// Direct child property presence counts for object paths.
    pub prop_presence: BTreeMap<String, u64>,
}

/// Complete privacy-aware profile exported by `--emit-sketch` and consumed by `--sketch`.
#[derive(Debug, Clone, Default)]
pub struct SynthProfile {
    /// Whether raw KLL samples were intentionally included.
    pub includes_kll: bool,
    /// Whether raw category strings were intentionally included.
    pub includes_categories: bool,
    /// Per-path profiles in deterministic sorted order.
    #[doc(hidden)]
    pub paths: Vec<PathProfile>,
}

impl SynthProfile {
    /// Builds a [`SynthProfile`] from a populated [`SchemaInferrer`].
    #[must_use]
    pub fn from_inferrer(
        inferrer: &SchemaInferrer,
        include_categories: bool,
        include_kll: bool,
    ) -> Self {
        let snaps = inferrer.snapshot(include_categories, include_kll);
        let paths = snaps
            .into_iter()
            .map(|(path, s)| path_profile_from_snapshot(path, s))
            .collect();
        Self {
            includes_kll: include_kll,
            includes_categories: include_categories,
            paths,
        }
    }

    /// Serializes this profile into the bounds-checked binary `STSP` format.
    #[must_use]
    pub fn encode(&self) -> Vec<u8> {
        let mut out = Vec::new();
        out.extend_from_slice(MAGIC);
        out.extend_from_slice(&VERSION.to_le_bytes());
        let mut flags = 0u16;
        if self.includes_kll {
            flags |= 1 << 0;
        }
        if self.includes_categories {
            flags |= 1 << 1;
        }
        out.extend_from_slice(&flags.to_le_bytes());
        out.extend_from_slice(&(self.paths.len() as u32).to_le_bytes());
        for p in &self.paths {
            write_str(&mut out, &p.path);
            out.extend_from_slice(&p.total_count.to_le_bytes());
            for &tc in &p.type_counts {
                out.extend_from_slice(&tc.to_le_bytes());
            }
            match p.int_bounds {
                Some((lo, hi)) => {
                    out.push(1);
                    out.extend_from_slice(&lo.to_le_bytes());
                    out.extend_from_slice(&hi.to_le_bytes());
                }
                None => out.push(0),
            }
            match p.num_bounds {
                Some((lo, hi)) => {
                    out.push(1);
                    out.extend_from_slice(&lo.to_bits().to_le_bytes());
                    out.extend_from_slice(&hi.to_bits().to_le_bytes());
                }
                None => out.push(0),
            }
            match p.str_len_bounds {
                Some((lo, hi)) => {
                    out.push(1);
                    out.extend_from_slice(&lo.to_le_bytes());
                    out.extend_from_slice(&hi.to_le_bytes());
                }
                None => out.push(0),
            }
            write_bytes(&mut out, &p.str_ull_bytes);
            match &p.dd_sketch_bytes {
                Some(b) => {
                    out.push(1);
                    write_bytes(&mut out, b);
                }
                None => out.push(0),
            }
            match &p.kll_samples {
                Some(levels) => {
                    out.push(1);
                    out.extend_from_slice(&(levels.len() as u32).to_le_bytes());
                    for lvl in levels {
                        out.extend_from_slice(&(lvl.len() as u32).to_le_bytes());
                        for &v in lvl {
                            out.extend_from_slice(&v.to_bits().to_le_bytes());
                        }
                    }
                }
                None => out.push(0),
            }
            match &p.categories {
                Some(cats) => {
                    out.push(1);
                    out.extend_from_slice(&(cats.len() as u32).to_le_bytes());
                    for (k, &v) in cats {
                        write_str(&mut out, k);
                        out.extend_from_slice(&v.to_le_bytes());
                    }
                }
                None => out.push(0),
            }
            out.extend_from_slice(&(p.detected_formats.len() as u16).to_le_bytes());
            for &fmt in &p.detected_formats {
                out.extend_from_slice(&(fmt as u16).to_le_bytes());
            }
            out.extend_from_slice(&(p.prop_presence.len() as u32).to_le_bytes());
            for (k, &v) in &p.prop_presence {
                write_str(&mut out, k);
                out.extend_from_slice(&v.to_le_bytes());
            }
        }
        out
    }

    /// Decodes an untrusted `STSP` profile buffer, validating all lengths, `UltraLogLog`, and
    /// `DdSketch` headers (rejecting OOM bombs, bad `alpha`, and trailing bytes).
    pub fn decode(bytes: &[u8]) -> Result<Self, String> {
        let mut r = Reader { buf: bytes, pos: 0 };
        let magic = r.take(4)?;
        if magic != MAGIC {
            return Err(String::from("invalid sketch profile magic"));
        }
        let version = r.u16()?;
        if version != VERSION {
            return Err(format!("unsupported sketch profile version {version}"));
        }
        let flags = r.u16()?;
        if (flags & !3) != 0 {
            return Err(format!("unknown sketch profile flags 0x{flags:x}"));
        }
        let includes_kll = (flags & 1) != 0;
        let includes_categories = (flags & 2) != 0;
        let path_count = r.u32()? as usize;
        if path_count > MAX_PATHS {
            return Err(String::from("sketch profile path count exceeds cap"));
        }
        let mut paths = Vec::with_capacity(path_count.min(256));
        for _ in 0..path_count {
            let path = r.str(MAX_PATH_BYTES)?;
            let total_count = r.u64()?;
            let mut type_counts = [0u64; 7];
            for slot in &mut type_counts {
                *slot = r.u64()?;
            }
            let int_bounds = match r.u8()? {
                0 => None,
                1 => {
                    let lo = r.i128()?;
                    let hi = r.i128()?;
                    if lo > hi {
                        return Err(String::from("invalid int_bounds ordering in sketch"));
                    }
                    Some((lo, hi))
                }
                _ => return Err(String::from("invalid int_bounds tag")),
            };
            let num_bounds = match r.u8()? {
                0 => None,
                1 => {
                    let lo = f64::from_bits(r.u64()?);
                    let hi = f64::from_bits(r.u64()?);
                    if !lo.is_finite() || !hi.is_finite() || lo > hi {
                        return Err(String::from("invalid num_bounds in sketch"));
                    }
                    Some((lo, hi))
                }
                _ => return Err(String::from("invalid num_bounds tag")),
            };
            let str_len_bounds = match r.u8()? {
                0 => None,
                1 => {
                    let lo = r.u32()?;
                    let hi = r.u32()?;
                    if lo > hi {
                        return Err(String::from("invalid str_len_bounds in sketch"));
                    }
                    Some((lo, hi))
                }
                _ => return Err(String::from("invalid str_len_bounds tag")),
            };
            let str_ull_bytes = r.bytes(MAX_SKETCH_BYTES)?;
            if !str_ull_bytes.is_empty() && UltraLogLog::decode(&str_ull_bytes).is_none() {
                return Err(String::from("corrupt UltraLogLog bytes in sketch profile"));
            }
            let dd_sketch_bytes = match r.u8()? {
                0 => None,
                1 => {
                    let b = r.bytes(MAX_SKETCH_BYTES)?;
                    if DdSketch::decode(&b).is_none() {
                        return Err(String::from(
                            "corrupt or invalid DdSketch in sketch profile",
                        ));
                    }
                    Some(b)
                }
                _ => return Err(String::from("invalid dd_sketch tag")),
            };
            let kll_samples = match r.u8()? {
                0 => None,
                1 => {
                    if !includes_kll {
                        return Err(String::from(
                            "sketch profile contains kll_samples without includes_kll flag",
                        ));
                    }
                    let n_lvls = r.u32()? as usize;
                    if n_lvls > MAX_KLL_LEVELS {
                        return Err(String::from("KLL level count exceeds cap"));
                    }
                    let mut levels = Vec::with_capacity(n_lvls);
                    for _ in 0..n_lvls {
                        let n_items = r.u32()? as usize;
                        if n_items > MAX_KLL_SAMPLES_PER_LEVEL {
                            return Err(String::from("KLL sample count exceeds cap"));
                        }
                        let mut lvl = Vec::with_capacity(n_items.min(256));
                        for _ in 0..n_items {
                            let v = f64::from_bits(r.u64()?);
                            if !v.is_finite() {
                                return Err(String::from("non-finite KLL sample in sketch"));
                            }
                            lvl.push(v);
                        }
                        levels.push(lvl);
                    }
                    Some(levels)
                }
                _ => return Err(String::from("invalid kll_samples tag")),
            };
            let categories = match r.u8()? {
                0 => None,
                1 => {
                    if !includes_categories {
                        return Err(String::from(
                            "sketch profile contains categories without includes_categories flag",
                        ));
                    }
                    let n_cats = r.u32()? as usize;
                    if n_cats > MAX_CATEGORIES {
                        return Err(String::from("category count exceeds cap"));
                    }
                    let mut map = BTreeMap::new();
                    for _ in 0..n_cats {
                        let k = r.str(MAX_PATH_BYTES)?;
                        let v = r.u64()?;
                        map.insert(k, v);
                    }
                    Some(map)
                }
                _ => return Err(String::from("invalid categories tag")),
            };
            let n_fmts = r.u16()? as usize;
            if n_fmts > 32 {
                return Err(String::from("detected_formats count exceeds cap"));
            }
            let mut detected_formats = Vec::with_capacity(n_fmts);
            for _ in 0..n_fmts {
                let raw = r.u16()?;
                if let Some(fmt) = StringFormat::from_u16(raw) {
                    detected_formats.push(fmt);
                }
            }
            let n_props = r.u32()? as usize;
            if n_props > MAX_PROPS {
                return Err(String::from("prop_presence count exceeds cap"));
            }
            let mut prop_presence = BTreeMap::new();
            for _ in 0..n_props {
                let k = r.str(MAX_PATH_BYTES)?;
                let v = r.u64()?;
                prop_presence.insert(k, v);
            }
            paths.push(PathProfile {
                path,
                total_count,
                type_counts,
                int_bounds,
                num_bounds,
                str_len_bounds,
                str_ull_bytes,
                dd_sketch_bytes,
                kll_samples,
                categories,
                detected_formats,
                prop_presence,
            });
        }
        if r.pos != r.buf.len() {
            return Err(String::from("trailing bytes in sketch profile"));
        }
        Ok(Self {
            includes_kll,
            includes_categories,
            paths,
        })
    }
}

fn path_profile_from_snapshot(path: String, s: PathStatsSnapshot) -> PathProfile {
    PathProfile {
        path,
        total_count: s.total_count,
        type_counts: s.type_counts,
        int_bounds: s.int_bounds,
        num_bounds: s.num_bounds,
        str_len_bounds: s.str_len_bounds,
        str_ull_bytes: s.str_ull_bytes,
        dd_sketch_bytes: s.dd_sketch_bytes,
        kll_samples: s.kll_samples,
        categories: s.str_top_k,
        detected_formats: s.detected_formats,
        prop_presence: s.prop_presence,
    }
}

fn write_bytes(out: &mut Vec<u8>, data: &[u8]) {
    out.extend_from_slice(&(data.len() as u32).to_le_bytes());
    out.extend_from_slice(data);
}

fn write_str(out: &mut Vec<u8>, s: &str) {
    write_bytes(out, s.as_bytes());
}

struct Reader<'a> {
    buf: &'a [u8],
    pos: usize,
}

impl<'a> Reader<'a> {
    fn take(&mut self, n: usize) -> Result<&'a [u8], String> {
        let end = self
            .pos
            .checked_add(n)
            .ok_or_else(|| String::from("truncated sketch profile"))?;
        if end > self.buf.len() {
            return Err(String::from("truncated sketch profile"));
        }
        let s = &self.buf[self.pos..end];
        self.pos = end;
        Ok(s)
    }

    fn u8(&mut self) -> Result<u8, String> {
        Ok(self.take(1)?[0])
    }

    fn u16(&mut self) -> Result<u16, String> {
        let b = self.take(2)?;
        Ok(u16::from_le_bytes([b[0], b[1]]))
    }

    fn u32(&mut self) -> Result<u32, String> {
        let b = self.take(4)?;
        Ok(u32::from_le_bytes([b[0], b[1], b[2], b[3]]))
    }

    fn u64(&mut self) -> Result<u64, String> {
        let b = self.take(8)?;
        Ok(u64::from_le_bytes([
            b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
        ]))
    }

    fn i128(&mut self) -> Result<i128, String> {
        let b = self.take(16)?;
        let mut arr = [0u8; 16];
        arr.copy_from_slice(b);
        Ok(i128::from_le_bytes(arr))
    }

    fn bytes(&mut self, cap: usize) -> Result<Vec<u8>, String> {
        let n = self.u32()? as usize;
        if n > cap {
            return Err(String::from("sketch profile field exceeds size cap"));
        }
        Ok(self.take(n)?.to_vec())
    }

    fn str(&mut self, cap: usize) -> Result<String, String> {
        let b = self.bytes(cap)?;
        String::from_utf8(b).map_err(|_| String::from("invalid UTF-8 in sketch profile"))
    }
}
