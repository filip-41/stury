//! Transient per-row error codes, [`ErrorMask`], and [`ErrorPolicy`] for vectorized expression
//! evaluation (`FailFast` by default, `Capture` inside `TRY ... CATCH`).

use alloc::boxed::Box;
use alloc::vec::Vec;

use crate::model::columnar::ValidityBitmap;

use super::super::EngineError;
use super::super::stdlib::mark_null;

/// Compact per-row runtime error discriminant captured transiently by [`ErrorMask`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
#[repr(u8)]
pub enum EvalErrorCode {
    /// Division or modulo by zero.
    DivisionByZero = 1,
    /// Incompatible operand types in a strict expression.
    TypeMismatch = 2,
    /// Strict `Sq` operator received an `absent` value.
    AbsentInStrictOp = 3,
    /// Signed integer or decimal arithmetic overflow.
    Overflow = 4,
    /// Invalid type cast or parse error.
    InvalidCast = 5,
}

impl EvalErrorCode {
    /// Converts this row error code into a fail-fast [`EngineError`].
    #[inline]
    #[must_use]
    pub const fn into_engine_error(self) -> EngineError {
        match self {
            Self::DivisionByZero => EngineError::DivisionByZero,
            Self::Overflow => EngineError::Overflow,
            Self::AbsentInStrictOp => {
                EngineError::TypeMismatch("absent operand in strict operation")
            }
            Self::TypeMismatch => EngineError::TypeMismatch("incompatible operand types"),
            Self::InvalidCast => EngineError::TypeMismatch("invalid cast"),
        }
    }
}

/// Transient per-row error mask used strictly during [`ErrorPolicy::Capture`] evaluation
/// (`try ... catch`). Never stored on [`crate::model::columnar::ColumnVector`] or [`crate::model::columnar::VectorBatch`].
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct ErrorMask {
    bitmap: Option<ValidityBitmap>,
    entries: Vec<(u32, EvalErrorCode)>,
    len: usize,
}

impl ErrorMask {
    /// Creates an empty [`ErrorMask`] sized for `len` rows with zero heap allocation.
    #[inline]
    #[must_use]
    pub const fn new(len: usize) -> Self {
        Self {
            bitmap: None,
            entries: Vec::new(),
            len,
        }
    }
    /// Returns the number of rows covered by this mask.
    #[inline]
    #[must_use]
    pub const fn len(&self) -> usize {
        self.len
    }
    /// Returns `true` if `self.len() == 0`.
    #[inline]
    #[must_use]
    pub const fn is_empty(&self) -> bool {
        self.len == 0
    }
    crate::model::ref_getters! {
        /// Returns `true` if at least one row recorded an error.
        fn any_error -> bool = |s| !s.entries.is_empty();
        /// Returns all sorted `(row, code)` error entries.
        fn entries -> &[(u32, EvalErrorCode)] = |s| &s.entries;
    }
    /// Returns `true` if `row` recorded an error.
    #[inline(always)]
    #[must_use]
    pub fn is_error(&self, row: usize) -> bool {
        self.bitmap
            .as_ref()
            .is_some_and(|bm| row < bm.len() && bm.is_valid(row))
    }
    /// Returns the error code recorded for `row`, if any.
    #[inline]
    #[must_use]
    pub fn code_at(&self, row: usize) -> Option<EvalErrorCode> {
        self.is_error(row)
            .then(|| {
                self.entries
                    .binary_search_by_key(&(row as u32), |&(r, _)| r)
                    .ok()
                    .map(|p| self.entries[p].1)
            })
            .flatten()
    }
    /// Records `code` for `row` (keeping existing error code if `row` already errored).
    pub fn set_error(&mut self, row: usize, code: EvalErrorCode) {
        self.len = self.len.max(row + 1);
        let bm = self
            .bitmap
            .get_or_insert_with(|| ValidityBitmap::all_null(self.len));
        while bm.len() < self.len {
            bm.push(false);
        }
        bm.set_valid(row);
        if let Err(pos) = self
            .entries
            .binary_search_by_key(&(row as u32), |&(r, _)| r)
        {
            self.entries.insert(pos, (row as u32, code));
        }
    }
    /// Marks every row in `0..self.len` as errored with `code`.
    pub fn set_all_errors(&mut self, code: EvalErrorCode) {
        if self.len == 0 {
            return;
        }
        self.bitmap = Some(ValidityBitmap::all_valid(self.len));
        if self.entries.len() == self.len {
            return;
        }
        let existing = core::mem::take(&mut self.entries);
        self.entries.reserve(self.len);
        let mut idx = 0usize;
        for r in 0..self.len as u32 {
            if idx < existing.len() && existing[idx].0 == r {
                self.entries.push(existing[idx]);
                idx += 1;
            } else {
                self.entries.push((r, code));
            }
        }
    }
}

/// Error-handling policy threaded transiently through vectorized expression evaluation.
#[derive(Debug)]
pub enum ErrorPolicy<'a> {
    /// Fail immediately on the first active-row runtime error (default).
    FailFast,
    /// Record per-row errors into a transient [`ErrorMask`] so `try ... catch` can resolve them.
    Capture(&'a mut ErrorMask),
}

impl ErrorPolicy<'_> {
    #[inline]
    pub(crate) fn record(&mut self, row: usize, code: EvalErrorCode) -> Result<(), EngineError> {
        match self {
            Self::FailFast => Err(code.into_engine_error()),
            Self::Capture(mask) => {
                mask.set_error(row, code);
                Ok(())
            }
        }
    }

    #[inline]
    pub(crate) fn record_all(
        &mut self,
        len: usize,
        code: EvalErrorCode,
    ) -> Result<(), EngineError> {
        match self {
            Self::FailFast => Err(code.into_engine_error()),
            Self::Capture(mask) => {
                mask.len = mask.len.max(len);
                mask.set_all_errors(code);
                Ok(())
            }
        }
    }

    #[inline]
    pub(super) fn is_error(&self, row: usize) -> bool {
        matches!(self, Self::Capture(mask) if mask.is_error(row))
    }
}

#[inline]
pub(super) fn policy_for(capture: bool, err: &mut ErrorMask) -> ErrorPolicy<'_> {
    if capture {
        ErrorPolicy::Capture(err)
    } else {
        ErrorPolicy::FailFast
    }
}

#[inline]
pub(super) fn propagate_arg_errors(
    err: &ErrorMask,
    len: usize,
    val_bm: &mut Option<ValidityBitmap>,
    abs_bm: &mut Option<Box<ValidityBitmap>>,
    policy: &mut ErrorPolicy<'_>,
) -> Result<(), EngineError> {
    for &(r, code) in err.entries() {
        let i = r as usize;
        policy.record(i, code)?;
        mark_null(val_bm, len, i);
        if let Some(ab) = abs_bm
            && i < ab.len()
        {
            ab.set_null(i);
        }
    }
    Ok(())
}
