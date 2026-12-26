//! RFC 9485 I-Regexp compiler and linear-time matcher backed by `regex-automata`.
//!
//! When `query-peg` is enabled, delegates to [`crate::engine::auto::regex::CompiledRegex`].
//! Otherwise validates/translates RFC 9485 directly onto `regex-automata`'s `PikeVM`.

#![forbid(unsafe_code)]

use alloc::sync::Arc;

#[cfg(feature = "query-peg")]
use crate::engine::auto::regex::{
    CompiledRegex, RegexOptions, RegexScratch, validate_and_translate_iregexp,
};

#[cfg(not(feature = "query-peg"))]
use {
    alloc::format,
    regex_automata::nfa::thompson::{self, pikevm, pikevm::PikeVM},
    regex_automata::util::syntax,
    regex_automata::{Anchored, Input},
};

#[cfg(not(feature = "query-peg"))]
const NFA_SIZE_LIMIT: usize = 2 * 1024 * 1024;

/// Reusable scratch state for [`IRegexp`] matching.
#[cfg(feature = "query-peg")]
pub(crate) struct IRegexpScratch(RegexScratch);

/// Reusable scratch state for [`IRegexp`] matching.
#[cfg(not(feature = "query-peg"))]
pub(crate) struct IRegexpScratch(Option<pikevm::Cache>);

impl IRegexpScratch {
    #[inline]
    pub(crate) fn new() -> Self {
        #[cfg(feature = "query-peg")]
        {
            Self(RegexScratch::new())
        }
        #[cfg(not(feature = "query-peg"))]
        {
            Self(None)
        }
    }

    #[cfg(not(feature = "query-peg"))]
    #[inline]
    fn cache_for(&mut self, vm: &PikeVM) -> &mut pikevm::Cache {
        let cache = self.0.get_or_insert_with(|| vm.create_cache());
        cache.reset(vm);
        cache
    }
}

#[cfg(not(feature = "query-peg"))]
fn build_vm(src: &str) -> Option<PikeVM> {
    PikeVM::builder()
        .syntax(syntax::Config::new().unicode(true).nest_limit(128))
        .thompson(thompson::Config::new().nfa_size_limit(Some(NFA_SIZE_LIMIT)))
        .build(src)
        .ok()
}

/// Compiled linear-time RFC 9485 I-Regexp matcher backed by `regex-automata`.
#[derive(Debug, Clone)]
pub struct IRegexp {
    #[cfg(feature = "query-peg")]
    re: Arc<CompiledRegex>,
    #[cfg(not(feature = "query-peg"))]
    full: Arc<PikeVM>,
    #[cfg(not(feature = "query-peg"))]
    search: Arc<PikeVM>,
}

impl IRegexp {
    /// Parses and compiles an RFC 9485 I-Regexp pattern.
    #[must_use]
    pub fn compile(pattern: &str) -> Option<Self> {
        #[cfg(feature = "query-peg")]
        {
            let body = validate_and_translate_iregexp(pattern).ok()?;
            let re = CompiledRegex::compile(
                &body,
                &RegexOptions {
                    unicode: true,
                    ..RegexOptions::default()
                },
            )
            .ok()?;
            Some(Self { re: Arc::new(re) })
        }
        #[cfg(not(feature = "query-peg"))]
        {
            let body = crate::engine::iregexp_syntax::parse_iregexp(pattern, true).ok()?;
            let anchored = format!(r"\A(?:{body})\z");
            Some(Self {
                full: Arc::new(build_vm(&anchored)?),
                search: Arc::new(build_vm(&body)?),
            })
        }
    }

    /// Evaluates full-string (`anchored = true`) or unanchored substring matching, reusing `sc`.
    #[inline]
    #[must_use]
    pub(crate) fn is_match_with(
        &self,
        input: &str,
        anchored: bool,
        sc: &mut IRegexpScratch,
    ) -> bool {
        #[cfg(feature = "query-peg")]
        {
            if anchored {
                self.re.is_full_match(input.as_bytes(), &mut sc.0)
            } else {
                self.re.is_match(input.as_bytes(), &mut sc.0)
            }
        }
        #[cfg(not(feature = "query-peg"))]
        {
            if anchored {
                self.full.is_match(
                    sc.cache_for(&self.full),
                    Input::new(input.as_bytes()).anchored(Anchored::Yes),
                )
            } else {
                self.search
                    .is_match(sc.cache_for(&self.search), Input::new(input.as_bytes()))
            }
        }
    }

    /// Evaluates full-string matching (RFC 9535 `match()`).
    #[inline]
    #[must_use]
    pub fn is_full_match(&self, input: &str) -> bool {
        self.is_match_with(input, true, &mut IRegexpScratch::new())
    }

    /// Evaluates unanchored substring matching (RFC 9535 `search()`).
    #[inline]
    #[must_use]
    pub fn is_search_match(&self, input: &str) -> bool {
        self.is_match_with(input, false, &mut IRegexpScratch::new())
    }
}

/// Returns `true` if `pattern` conforms strictly to RFC 9485 I-Regexp.
#[inline]
#[must_use]
pub fn is_valid_iregexp(pattern: &str) -> bool {
    #[cfg(feature = "query-peg")]
    {
        crate::engine::auto::regex::is_valid_iregexp(pattern)
    }
    #[cfg(not(feature = "query-peg"))]
    {
        crate::engine::iregexp_syntax::parse_iregexp(pattern, false).is_ok()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn iregexp_rejects_double_quantifiers_and_decouples_validation_from_cap() {
        assert!(!is_valid_iregexp("(){1}*"));
        assert!(!is_valid_iregexp("(){1}{2}"));
        assert!(IRegexp::compile("(){1}*").is_none());
        assert!(IRegexp::compile("(){1}{2}").is_none());
        if !cfg!(miri) {
            assert!(IRegexp::compile("(){1000000}").unwrap().is_full_match(""));
        }
        assert!(is_valid_iregexp("a{5000}"));
        assert!(IRegexp::compile("a{5000}").is_none());
    }
}
