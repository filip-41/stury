#![allow(dead_code)]

#[cfg(feature = "std")]
pub mod mocks;

#[cfg(feature = "std")]
pub mod parquet_fixture;

#[cfg(feature = "cli")]
pub mod cli;

#[cfg(feature = "cst")]
pub mod cst;

#[cfg(feature = "__columnar")]
pub mod columnar;

#[cfg(all(feature = "std", feature = "query-core"))]
pub mod sql;

/// Simple `Vec<u8>` sink implementing [`stury::host::ByteWrite`].
#[derive(Default, Debug, Clone)]
pub struct VecByteWrite(pub Vec<u8>);

impl VecByteWrite {
    pub fn new() -> Self {
        Self(Vec::new())
    }

    pub fn into_string(self) -> String {
        String::from_utf8(self.0).expect("utf8 ByteWrite output")
    }

    pub fn as_str(&self) -> &str {
        core::str::from_utf8(&self.0).expect("utf8 ByteWrite output")
    }
}

impl stury::host::ByteWrite for VecByteWrite {
    fn write(&mut self, buf: &[u8]) -> Result<usize, stury::host::IoError> {
        self.0.extend_from_slice(buf);
        Ok(buf.len())
    }

    fn flush(&mut self) -> Result<(), stury::host::IoError> {
        Ok(())
    }
}

pub fn compact_write_opts() -> stury::model::write::WriteOptions {
    let mut o = stury::model::write::WriteOptions::default();
    o.compact = true;
    o
}

pub fn sorted_compact_write_opts() -> stury::model::write::WriteOptions {
    let mut o = stury::model::write::WriteOptions::default();
    o.compact = true;
    o.sort_keys = true;
    o
}

pub fn ascii_write_opts() -> stury::model::write::WriteOptions {
    let mut o = stury::model::write::WriteOptions::default();
    o.ascii = true;
    o
}

pub fn tab_write_opts() -> stury::model::write::WriteOptions {
    let mut o = stury::model::write::WriteOptions::default();
    o.tab = true;
    o
}

#[track_caller]
pub fn assert_contains_all(haystack: &str, needles: &[&str]) {
    for &n in needles {
        assert!(haystack.contains(n), "expected {n:?} in:\n{haystack}");
    }
}

pub struct FlagCancel(pub core::sync::atomic::AtomicBool);

impl FlagCancel {
    pub const fn new(cancelled: bool) -> Self {
        Self(core::sync::atomic::AtomicBool::new(cancelled))
    }
}

impl stury::host::CancelToken for FlagCancel {
    fn is_cancelled(&self) -> bool {
        self.0.load(core::sync::atomic::Ordering::Relaxed)
    }
}

pub fn encode_utf16(s: &str, be: bool, with_bom: bool) -> Vec<u8> {
    let mut out = Vec::new();
    if with_bom {
        out.extend_from_slice(if be { &[0xFE, 0xFF] } else { &[0xFF, 0xFE] });
    }
    for u in s.encode_utf16() {
        out.extend_from_slice(&if be { u.to_be_bytes() } else { u.to_le_bytes() });
    }
    out
}

pub fn encode_utf32(s: &str, be: bool, with_bom: bool) -> Vec<u8> {
    let mut out = Vec::new();
    if with_bom {
        out.extend_from_slice(if be {
            &[0x00, 0x00, 0xFE, 0xFF]
        } else {
            &[0xFF, 0xFE, 0x00, 0x00]
        });
    }
    for ch in s.chars() {
        let u = ch as u32;
        out.extend_from_slice(&if be { u.to_be_bytes() } else { u.to_le_bytes() });
    }
    out
}

#[cfg(all(feature = "std", feature = "fmt-json"))]
mod json_find_key {
    use stury::formats::json::{ParseOptions, parse};
    use stury::kern::{IsaTier, detect_tier};
    use stury::model::{
        DemandSink, NodeKind, NodeRole, ParseError, ParseErrorKind, SinkAction, node_flags,
        unescape_json_string_append,
    };

    #[derive(Debug, Clone, Copy, PartialEq, Eq)]
    pub struct FoundSpan {
        pub lo: u64,
        pub end: u64,
        pub kind: NodeKind,
        pub flags: u16,
    }

    struct FindFirstKeySink<'a> {
        src: &'a [u8],
        key: &'a [u8],
        depth: usize,
        matched_key: bool,
        capturing_container: Option<(u64, NodeKind)>,
        found: Option<FoundSpan>,
        oom: bool,
        decode_buf: Vec<u8>,
    }

    impl<'a> FindFirstKeySink<'a> {
        const fn new(src: &'a [u8], key: &'a [u8]) -> Self {
            Self {
                src,
                key,
                depth: 0,
                matched_key: false,
                capturing_container: None,
                found: None,
                oom: false,
                decode_buf: Vec::new(),
            }
        }
    }

    impl DemandSink for FindFirstKeySink<'_> {
        type Regs = ();

        fn init_regs(&mut self) {}
        fn finish_regs(&mut self, _: ()) {}

        fn on_scalar(
            &mut self,
            _: (),
            lo: u64,
            len: u32,
            kind: NodeKind,
            role: NodeRole,
            flags: u16,
        ) -> ((), SinkAction) {
            if self.depth == 0 {
                return ((), SinkAction::Stop);
            }
            if self.depth == 1 {
                if role == NodeRole::Key {
                    let raw = &self.src[lo as usize..lo as usize + len as usize];
                    self.matched_key = if (flags & node_flags::NEEDS_DECODE) == 0 {
                        raw == self.key
                    } else {
                        self.decode_buf.clear();
                        if unescape_json_string_append(raw, &mut self.decode_buf).is_err() {
                            self.oom = true;
                            return ((), SinkAction::Abort);
                        }
                        self.decode_buf.as_slice() == self.key
                    };
                    if !self.matched_key {
                        return ((), SinkAction::SkipSubtree);
                    }
                } else if self.matched_key {
                    self.found = Some(FoundSpan {
                        lo,
                        end: lo + u64::from(len),
                        kind,
                        flags,
                    });
                    return ((), SinkAction::Stop);
                }
            }
            ((), SinkAction::Continue)
        }

        fn on_open(&mut self, _: (), lo: u64, kind: NodeKind, _: NodeRole) -> ((), SinkAction) {
            if self.depth == 0 && kind != NodeKind::Object {
                return ((), SinkAction::Stop);
            }
            if self.depth == 1 && self.matched_key {
                self.capturing_container = Some((lo, kind));
                self.matched_key = false;
            }
            self.depth += 1;
            ((), SinkAction::Continue)
        }

        fn on_close(&mut self, _: (), close_offset: u64, _: NodeKind) -> ((), SinkAction) {
            self.depth -= 1;
            if self.depth == 1
                && let Some((lo, kind)) = self.capturing_container.take()
            {
                self.found = Some(FoundSpan {
                    lo,
                    end: close_offset + 1,
                    kind,
                    flags: 0,
                });
                return ((), SinkAction::Stop);
            }
            ((), SinkAction::Continue)
        }
    }

    pub fn find_first_key_with_tier(
        src: &[u8],
        key: &[u8],
        tier: IsaTier,
        opts: ParseOptions,
    ) -> Result<Option<FoundSpan>, ParseError> {
        let mut sink = FindFirstKeySink::new(src, key);
        match parse(src, &mut sink, opts.with_tier(tier)) {
            Ok(_) => Ok(sink.found),
            Err(e) if e.kind == ParseErrorKind::SinkAborted && sink.oom => {
                Err(ParseError::from_u64(e.offset, ParseErrorKind::OutOfMemory))
            }
            Err(e) => Err(e),
        }
    }

    pub fn find_first_key(src: &[u8], key: &[u8]) -> Result<Option<FoundSpan>, ParseError> {
        find_first_key_with_tier(src, key, detect_tier(), ParseOptions::default())
    }
}

#[cfg(all(feature = "std", feature = "fmt-json"))]
#[allow(unused_imports)]
pub use json_find_key::{FoundSpan, find_first_key, find_first_key_with_tier};
