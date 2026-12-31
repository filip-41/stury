//! CST driver dispatch and comment-preserving JSONC/JSON5 formatting helpers.

#![forbid(unsafe_code)]

use alloc::vec::Vec;

#[allow(unused_imports)]
use crate::formats as fmts;
use crate::model::SourceError;
use crate::model::cst::driver::CstEditDriver;
use crate::model::cst::source::SourceBuf;
use crate::model::cst::tree::{ChildId, CstTree};
use crate::model::diag::EditError;
use crate::model::format::FormatId as F;
use crate::model::write::{FactsPolicy, WriteOptions};

use super::read::ed;
use super::{ReadOptions, with_doc_tape};

/// Error returned by [`try_format_json_cst`].
pub(crate) enum CstFormatError {
    Source(SourceError),
    Edit(F, EditError),
}

impl From<SourceError> for CstFormatError {
    fn from(e: SourceError) -> Self {
        Self::Source(e)
    }
}

fn render_cst_with_trailing_nl(tree: &CstTree) -> Vec<u8> {
    let mut out = if tree.is_clean() {
        tree.source().as_bytes().to_vec()
    } else {
        tree.render()
    };
    if !out.is_empty() && !out.ends_with(b"\n") {
        out.push(b'\n');
    }
    out
}

pub(super) fn source_buf(fmt: F, bytes: &[u8]) -> Result<SourceBuf, SourceError> {
    SourceBuf::from_utf8(bytes.to_vec()).map_err(|e| ed(fmt, EditError::Limit(e)))
}

/// Returns the lossless [`CstEditDriver`] for `fmt` when supported and compiled in.
#[must_use]
pub(crate) fn cst_driver(fmt: F) -> Option<&'static dyn CstEditDriver> {
    match fmt {
        #[cfg(feature = "fmt-json")]
        F::Json | F::Jsonc | F::Json5 => {
            fmts::json::cst::JsonDialect::from_format_id(fmt).map(fmts::json::cst::json_driver)
        }
        #[cfg(feature = "fmt-yaml")]
        F::Yaml => Some(fmts::yaml::cst::yaml_driver()),
        #[cfg(feature = "fmt-xml")]
        F::Xml => Some(fmts::xml::cst::xml_driver()),
        #[cfg(feature = "fmt-html")]
        F::Html => Some(fmts::html::cst::html_driver()),
        #[cfg(feature = "fmt-markdown")]
        F::Markdown => Some(fmts::markdown::cst::markdown_driver()),
        #[cfg(feature = "fmt-config")]
        F::Toml => Some(fmts::toml::toml_driver()),
        #[cfg(feature = "fmt-config")]
        F::Hcl => Some(fmts::hcl::hcl_driver()),
        #[cfg(feature = "fmt-config")]
        F::Ini => Some(fmts::ini::ini_driver()),
        #[cfg(feature = "fmt-config")]
        F::Dotenv => Some(fmts::dotenv::dotenv_driver()),
        #[cfg(feature = "fmt-config")]
        F::Properties => Some(fmts::properties::properties_driver()),
        #[cfg(feature = "fmt-config")]
        F::Lua => Some(fmts::lua::lua_driver()),
        #[cfg(feature = "fmt-protobuf")]
        F::Textproto => Some(fmts::protobuf::cst::textproto_driver()),
        _ => None,
    }
}

/// Formats JSONC/JSON5/YAML/TOML/XML inputs via the lossless CST driver when comments/style
/// can be preserved.
pub(crate) fn try_format_json_cst(
    bytes: &[u8],
    from: F,
    to: F,
    ro: &ReadOptions,
    opts: &WriteOptions,
) -> Result<Option<Vec<u8>>, CstFormatError> {
    let plain_preserve = ro.preserve_facts
        && !(opts.sort_keys
            || opts.ascii
            || opts.color
            || opts.raw_output
            || opts.join_output
            || opts.nul_terminated);
    if plain_preserve
        && from == to
        && matches!(from, F::Yaml | F::Toml | F::Xml)
        && !opts.compact
        && let Some(drv) = cst_driver(from)
    {
        // Always run full semantic validation (duplicate keys, YAML alias/depth caps,
        // TOML 1.0 vs 1.1 rules, XML namespaces/entities) before returning preserved bytes.
        with_doc_tape::<(), SourceError>(bytes, from, ro, |_, _| Ok(()))?;
        let src = source_buf(from, bytes).map_err(CstFormatError::Source)?;
        let _tree = drv.parse(src).map_err(|e| CstFormatError::Edit(from, e))?;
        if opts.indent == 2 && !opts.tab {
            return Ok(Some(bytes.to_vec()));
        }
        if matches!(from, F::Yaml | F::Xml) {
            let mut tree = _tree;
            match drv.reflow_root(&mut tree, opts.indent as usize, opts.tab) {
                Ok(()) => return Ok(Some(render_cst_with_trailing_nl(&tree))),
                Err(EditError::LayoutConflict) if opts.facts_policy != FactsPolicy::Refuse => {
                    return Ok(None);
                }
                Err(e) => return Err(CstFormatError::Edit(to, e)),
            }
        }
    }
    let eligible = matches!(from, F::Jsonc | F::Json5)
        && matches!(to, F::Jsonc | F::Json5)
        && from.is_strict_subset_of(to)
        && plain_preserve;
    let Some(drv) = eligible.then(|| cst_driver(from)).flatten() else {
        return Ok(None);
    };
    if ro.max_depth.is_some() || ro.max_nodes.is_some() {
        with_doc_tape::<(), SourceError>(bytes, from, ro, |_, _| Ok(()))?;
    }
    let src = SourceBuf::from_utf8(bytes.to_vec())
        .map_err(|e| CstFormatError::Edit(from, EditError::Limit(e)))?;
    let mut tree = drv.parse(src).map_err(|e| CstFormatError::Edit(from, e))?;
    let root = drv
        .root_value_node(&tree)
        .ok_or(CstFormatError::Edit(to, EditError::InvalidTarget))?;
    let cid = ChildId::node(root).map_err(|e| CstFormatError::Edit(to, EditError::Limit(e)))?;
    let res = if opts.compact {
        drv.block_to_flow(&mut tree, cid)
    } else {
        drv.flow_to_block(&mut tree, cid, opts.indent as usize, opts.tab)
    };
    match res {
        Ok(()) | Err(EditError::InvalidTarget) => {}
        Err(EditError::LayoutConflict) if opts.facts_policy != FactsPolicy::Refuse => {
            return Ok(None);
        }
        Err(e) => return Err(CstFormatError::Edit(to, e)),
    }
    Ok(Some(render_cst_with_trailing_nl(&tree)))
}

/// Formats `bytes` losslessly via the Layer-5 CST driver's `CstEditDriver::reflow_root`.
///
/// Only formats with verified lossless `reflow_root` implementations (`Json`, `Jsonc`, `Json5`,
/// `Yaml`, `Xml`) are allowlisted; unsupported formats and [`EditError::LayoutConflict`] return
/// `Ok(None)` without falling back to comment-stripping tree writers.
pub fn format_cst_bytes(
    bytes: &[u8],
    fmt: F,
    indent: u8,
    tab: bool,
) -> Result<Option<Vec<u8>>, SourceError> {
    if !matches!(fmt, F::Json | F::Jsonc | F::Json5 | F::Yaml | F::Xml) {
        return Ok(None);
    }
    let Some(drv) = cst_driver(fmt) else {
        return Ok(None);
    };
    let src = source_buf(fmt, bytes)?;
    let mut tree = drv.parse(src).map_err(|e| ed(fmt, e))?;
    match drv.reflow_root(&mut tree, indent as usize, tab) {
        Ok(()) => {}
        Err(EditError::LayoutConflict) => return Ok(None),
        Err(e) => return Err(ed(fmt, e)),
    }
    Ok(Some(render_cst_with_trailing_nl(&tree)))
}
