//! CST driver dispatch and comment-preserving JSONC/JSON5 formatting helpers.

#![forbid(unsafe_code)]

use alloc::vec::Vec;

#[allow(unused_imports)]
use crate::formats as fmts;
use crate::model::SourceError;
use crate::model::cst::driver::CstEditDriver;
use crate::model::cst::source::SourceBuf;
use crate::model::cst::tree::ChildId;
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

/// Formats JSONC/JSON5 inputs via the lossless CST driver when comments/style can be preserved.
pub(crate) fn try_format_json_cst(
    bytes: &[u8],
    from: F,
    to: F,
    ro: &ReadOptions,
    opts: &WriteOptions,
) -> Result<Option<Vec<u8>>, CstFormatError> {
    let eligible = matches!(from, F::Jsonc | F::Json5)
        && matches!(to, F::Jsonc | F::Json5)
        && from.is_strict_subset_of(to)
        && ro.preserve_facts
        && !(opts.sort_keys
            || opts.ascii
            || opts.color
            || opts.raw_output
            || opts.join_output
            || opts.nul_terminated);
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
    let mut out = if tree.is_clean() {
        tree.source().as_bytes().to_vec()
    } else {
        tree.render()
    };
    if !out.is_empty() && !out.ends_with(b"\n") {
        out.push(b'\n');
    }
    Ok(Some(out))
}
