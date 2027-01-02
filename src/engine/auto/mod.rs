//! Linear-time regex engine and cut-bounded `~peg` runtime (`no_std + alloc`,
//! `#![forbid(unsafe_code)]`, zero global state, zero `lang` dependencies).

#![forbid(unsafe_code)]

pub(crate) mod peg;
pub(crate) mod regex;

pub use peg::{
    CapEventKind, CapSlot, PACKRAT_TABLE_BYTES, PegBatchOptions, PegEngine, PegError, PegFailure,
    PegLimits, PegMatch, PegScratch, PegStatus, PegTapeResult, SourceLoc, offset_to_line_col,
};
pub use regex::{
    CaptureBackendKind, CompiledRegex, RegexBackendKind, RegexCache, RegexError, RegexOptions,
    RegexScratch, compile_iregexp, is_valid_iregexp,
};
