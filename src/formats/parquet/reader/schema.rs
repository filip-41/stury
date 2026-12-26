//! Hierarchical Apache Parquet schema tree parser (`Struct`, 3-level & 2-level `List`,
//! `Map` / `MapKeyValue`, and bare `Repeated` groups) computing exact Dremel definition and
//! repetition levels for every node and leaf column.

use alloc::boxed::Box;
use alloc::string::String;
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;

use crate::model::columnar::{LogicalType, TimeUnit};

use super::super::ParquetError;
use super::super::prune::ColumnMeta;
use super::super::thrift::{
    ParquetLogicalType, ParquetTimeUnit, PhysicalType, RepetitionType, SchemaElement,
};

const MAX_SCHEMA_DEPTH: usize = 128;

/// Structural kind of a node in a parsed Parquet schema tree.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum SchemaNodeKind {
    /// Physical leaf column backed by one `ColumnChunk` per row group.
    Leaf,
    /// Fixed-schema group mapped to [`LogicalType::Struct`].
    Struct,
    /// Parquet `LIST` (3-level or 2-level) mapped to [`LogicalType::List`].
    List,
    /// Parquet `MAP` / `MAP_KEY_VALUE` mapped to Arrow-compatible `List<Struct<key, value>>`.
    Map,
    /// Legacy bare `REPEATED` primitive or group without a `LIST`/`MAP` wrapper.
    Repeated,
}

/// One node in a parsed Parquet [`SchemaTree`].
#[derive(Debug, Clone)]
pub(crate) struct SchemaNode {
    pub(crate) kind: SchemaNodeKind,
    pub(crate) name: String,
    /// Definition level threshold where this node itself is present (non-null).
    pub(crate) def_level: u8,
    /// For `List` / `Map` / `Repeated`: definition level of the inner repeated wrapper.
    /// `def >= inner_def` => at least one element/entry; `def_level <= def < inner_def` => empty.
    pub(crate) inner_def: u8,
    /// For `List` / `Map` / `Repeated`: repetition level of the inner repeated wrapper.
    /// `rep >= inner_rep` on the next slot => current list/map continues with another entry.
    pub(crate) inner_rep: u8,
    /// Contiguous range `[leaf_lo..leaf_hi)` into [`SchemaTree::leaves`].
    pub(crate) leaf_lo: usize,
    pub(crate) leaf_hi: usize,
    /// Child node indices in [`SchemaTree::nodes`].
    pub(crate) children: Vec<usize>,
    /// Resolved stury [`LogicalType`] for this node.
    pub(crate) logical_type: LogicalType,
}

/// Parsed hierarchical Parquet schema tree with both top-level and physical-leaf metadata.
#[derive(Debug, Clone)]
pub(crate) struct SchemaTree {
    pub(crate) nodes: Vec<SchemaNode>,
    /// Physical leaf column metadata in pre-order (matches `RowGroup::columns`).
    pub(crate) leaves: Vec<ColumnMeta>,
    /// Maximum repetition level per physical leaf column (parallel to `leaves`).
    pub(crate) leaf_max_rep: Vec<u8>,
    /// Top-level column metadata (1:1 with `nodes[root].children`).
    pub(crate) top_schema: Vec<ColumnMeta>,
    /// Root `SchemaNode` index (always `0`).
    pub(crate) root: usize,
}

impl SchemaTree {
    /// Returns the node index for top-level column `top_col`.
    #[inline]
    pub(crate) fn top_node_idx(&self, top_col: usize) -> Option<usize> {
        self.nodes[self.root].children.get(top_col).copied()
    }

    /// Returns `true` iff top-level column `top_col` is a flat single-leaf column eligible for the
    /// zero-overhead flat streaming cursor (`max_rep == 0` and `max_def <= 1`).
    #[inline]
    pub(crate) fn is_flat_top_col(&self, top_col: usize) -> bool {
        let Some(nidx) = self.top_node_idx(top_col) else {
            return false;
        };
        let node = &self.nodes[nidx];
        node.kind == SchemaNodeKind::Leaf
            && self.leaf_max_rep[node.leaf_lo] == 0
            && self.leaves[node.leaf_lo].max_def_level <= 1
    }

    /// Returns the contiguous `[leaf_lo..leaf_hi)` physical leaf range for top-level column `top_col`.
    #[inline]
    pub(crate) fn top_col_leaf_range(&self, top_col: usize) -> Option<(usize, usize)> {
        let nidx = self.top_node_idx(top_col)?;
        let n = &self.nodes[nidx];
        Some((n.leaf_lo, n.leaf_hi))
    }
}

fn make_decimal(
    precision: i32,
    scale: i32,
    err: &'static str,
) -> Result<(LogicalType, bool, bool), ParquetError> {
    if !(1..=38).contains(&precision) || !(-128..=127).contains(&scale) {
        return Err(ParquetError::Corrupt(err));
    }
    Ok((
        LogicalType::Decimal {
            precision: precision as u8,
            scale: scale as i8,
        },
        false,
        false,
    ))
}

pub(super) fn map_logical_type(
    el: &SchemaElement,
    phys: PhysicalType,
) -> Result<(LogicalType, bool, bool), ParquetError> {
    let plain = |lt| Ok((lt, false, false));
    if let Some(lt) = el.logical_type {
        match lt {
            ParquetLogicalType::String | ParquetLogicalType::Json => {
                return plain(LogicalType::Utf8);
            }
            ParquetLogicalType::Date => return plain(LogicalType::Date32),
            ParquetLogicalType::Unknown => return plain(LogicalType::Null),
            ParquetLogicalType::Uuid => {
                if phys == PhysicalType::FixedLenByteArray && el.type_length == Some(16) {
                    return plain(LogicalType::Utf8);
                }
                return plain(LogicalType::Binary);
            }
            ParquetLogicalType::Decimal { scale, precision } => {
                return make_decimal(precision, scale, "invalid Parquet Decimal precision/scale");
            }
            ParquetLogicalType::Timestamp {
                is_adjusted_to_utc,
                unit,
            } => {
                let unit = match unit {
                    ParquetTimeUnit::Millis => TimeUnit::Millisecond,
                    ParquetTimeUnit::Micros => TimeUnit::Microsecond,
                    ParquetTimeUnit::Nanos => TimeUnit::Nanosecond,
                };
                return plain(LogicalType::Timestamp64 {
                    unit,
                    tz_id: u16::from(is_adjusted_to_utc),
                });
            }
            ParquetLogicalType::Integer {
                bit_width,
                is_signed,
            } => {
                return match (is_signed, bit_width) {
                    (true, ..=32) | (false, 8 | 16) => plain(LogicalType::Int32),
                    (true, _) => plain(LogicalType::Int64),
                    (false, 32) => Ok((LogicalType::Int64, true, false)),
                    (false, 64) => Ok((LogicalType::UInt64, false, true)),
                    _ => Err(ParquetError::Corrupt("invalid INTEGER bit_width")),
                };
            }
            ParquetLogicalType::Map | ParquetLogicalType::List | ParquetLogicalType::Other => {}
        }
    }

    // Legacy ConvertedType fallback.
    if let Some(ct) = el.converted_type {
        match ct {
            0 | 4 | 19 => return plain(LogicalType::Utf8),
            5 => {
                return make_decimal(
                    el.precision.unwrap_or(18),
                    el.scale.unwrap_or(0),
                    "invalid ConvertedType DECIMAL",
                );
            }
            6 => return plain(LogicalType::Date32),
            9 | 10 => {
                let unit = if ct == 9 {
                    TimeUnit::Millisecond
                } else {
                    TimeUnit::Microsecond
                };
                return plain(LogicalType::Timestamp64 { unit, tz_id: 1 });
            }
            11 | 12 | 15 | 16 | 17 => return plain(LogicalType::Int32),
            13 => return Ok((LogicalType::Int64, true, false)),
            14 => return Ok((LogicalType::UInt64, false, true)),
            18 => return plain(LogicalType::Int64),
            _ => {}
        }
    }

    plain(match phys {
        PhysicalType::Boolean => LogicalType::Bool,
        PhysicalType::Int32 => LogicalType::Int32,
        PhysicalType::Int64 | PhysicalType::Int96 => LogicalType::Int64,
        PhysicalType::Float | PhysicalType::Double => LogicalType::Float64,
        PhysicalType::ByteArray | PhysicalType::FixedLenByteArray => LogicalType::Binary,
    })
}

struct ParseFrame {
    node_idx: usize,
    elem_idx: usize,
    parent_node_idx: Option<usize>,
    parent_slot: usize,
    next_child: usize,
    n_children: usize,
    child_def: u8,
    child_rep: u8,
    cur_def: u8,
    cur_rep: u8,
    depth: usize,
    suppress_self_repeat: bool,
    child_suppress_repeat: bool,
}

fn wrap_repeated(
    nodes: &mut Vec<SchemaNode>,
    name: &str,
    inner_idx: usize,
    def_level: u8,
    rep_level: u8,
    leaf_lo: usize,
    leaf_hi: usize,
) -> usize {
    let elem_ty = nodes[inner_idx].logical_type.clone();
    let idx = nodes.len();
    nodes.push(SchemaNode {
        kind: SchemaNodeKind::Repeated,
        name: String::from(name),
        def_level,
        inner_def: def_level,
        inner_rep: rep_level,
        leaf_lo,
        leaf_hi,
        children: vec![inner_idx],
        logical_type: LogicalType::List(Box::new(elem_ty)),
    });
    idx
}

/// Parses a Parquet footer's pre-order `SchemaElement` list into a validated [`SchemaTree`].
pub(super) fn build_schema_tree(schema: &[SchemaElement]) -> Result<SchemaTree, ParquetError> {
    if schema.is_empty() {
        return Err(ParquetError::Corrupt("empty Parquet schema"));
    }
    if schema[0].physical_type.is_some() {
        return Err(ParquetError::Corrupt(
            "root SchemaElement cannot have physical type",
        ));
    }
    let root_n = usize::try_from(schema[0].num_children.unwrap_or(0))
        .map_err(|_| ParquetError::Corrupt("negative root num_children"))?;
    if root_n > schema.len() - 1 {
        return Err(ParquetError::Corrupt(
            "root num_children exceeds schema length",
        ));
    }

    let mut nodes: Vec<SchemaNode> = Vec::with_capacity(schema.len());
    let mut leaves: Vec<ColumnMeta> = Vec::new();
    let mut leaf_max_rep: Vec<u8> = Vec::new();
    let mut stack: Vec<ParseFrame> = Vec::with_capacity(16);

    nodes.push(SchemaNode {
        kind: SchemaNodeKind::Struct,
        name: schema[0].name.clone(),
        def_level: 0,
        inner_def: 0,
        inner_rep: 0,
        leaf_lo: 0,
        leaf_hi: 0,
        children: vec![0; root_n],
        logical_type: LogicalType::Null,
    });
    stack.push(ParseFrame {
        node_idx: 0,
        elem_idx: 0,
        parent_node_idx: None,
        parent_slot: 0,
        next_child: 0,
        n_children: root_n,
        child_def: 0,
        child_rep: 0,
        cur_def: 0,
        cur_rep: 0,
        depth: 0,
        suppress_self_repeat: false,
        child_suppress_repeat: false,
    });

    let mut cursor = 1usize;
    while let Some(top) = stack.last_mut() {
        if top.next_child == top.n_children {
            let frame = stack.pop().unwrap();
            let leaf_hi = leaves.len();
            let kind = nodes[frame.node_idx].kind;
            let logical_type = match kind {
                SchemaNodeKind::Struct => {
                    let fields: Vec<(Box<str>, LogicalType)> = nodes[frame.node_idx]
                        .children
                        .iter()
                        .map(|&c| {
                            (
                                Box::from(nodes[c].name.as_str()),
                                nodes[c].logical_type.clone(),
                            )
                        })
                        .collect();
                    LogicalType::Struct(Arc::from(fields))
                }
                SchemaNodeKind::List | SchemaNodeKind::Repeated => {
                    let elem_idx = nodes[frame.node_idx].children[0];
                    LogicalType::List(Box::new(nodes[elem_idx].logical_type.clone()))
                }
                SchemaNodeKind::Map => {
                    let fields: Vec<(Box<str>, LogicalType)> = nodes[frame.node_idx]
                        .children
                        .iter()
                        .map(|&c| {
                            (
                                Box::from(nodes[c].name.as_str()),
                                nodes[c].logical_type.clone(),
                            )
                        })
                        .collect();
                    LogicalType::List(Box::new(LogicalType::Struct(Arc::from(fields))))
                }
                SchemaNodeKind::Leaf => unreachable!(),
            };
            let leaf_lo = nodes[frame.node_idx].leaf_lo;
            nodes[frame.node_idx].leaf_hi = leaf_hi;
            nodes[frame.node_idx].logical_type = logical_type;

            let mut result_idx = frame.node_idx;
            if let Some(parent_idx) = frame.parent_node_idx {
                let se = &schema[frame.elem_idx];
                if kind == SchemaNodeKind::Struct
                    && se.repetition_type == Some(RepetitionType::Repeated)
                    && !frame.suppress_self_repeat
                {
                    result_idx = wrap_repeated(
                        &mut nodes,
                        &se.name,
                        frame.node_idx,
                        frame.cur_def,
                        frame.cur_rep,
                        leaf_lo,
                        leaf_hi,
                    );
                }
                nodes[parent_idx].children[frame.parent_slot] = result_idx;
            }
            continue;
        }

        let slot = top.next_child;
        top.next_child += 1;
        let parent_node_idx = top.node_idx;
        let parent_def = top.child_def;
        let parent_rep = top.child_rep;
        let depth = top.depth + 1;
        let suppress_self = top.child_suppress_repeat;

        if depth > MAX_SCHEMA_DEPTH {
            return Err(ParquetError::Corrupt(
                "Parquet schema nesting depth limit exceeded",
            ));
        }
        let elem_idx = cursor;
        let el = schema
            .get(elem_idx)
            .ok_or(ParquetError::Corrupt("truncated Parquet schema tree"))?;
        cursor += 1;

        let has_children = el.num_children.is_some();
        if el.physical_type.is_some() && has_children && el.num_children.unwrap_or(0) > 0 {
            return Err(ParquetError::Corrupt(
                "SchemaElement cannot have both physical_type and children",
            ));
        }
        let rep = el.repetition_type.unwrap_or(RepetitionType::Optional);
        if nodes[parent_node_idx].kind == SchemaNodeKind::Map
            && slot == 0
            && rep != RepetitionType::Required
        {
            return Err(ParquetError::Corrupt("Parquet MAP key must be REQUIRED"));
        }

        let cur_def = parent_def
            .checked_add(u8::from(rep != RepetitionType::Required))
            .ok_or(ParquetError::Corrupt("definition level overflow"))?;
        let cur_rep = parent_rep
            .checked_add(u8::from(rep == RepetitionType::Repeated))
            .ok_or(ParquetError::Corrupt("repetition level overflow"))?;

        // Primitive leaf node.
        if let Some(phys) = el.physical_type {
            let (logical_type, is_uint32, is_uint64) = map_logical_type(el, phys)?;
            let leaf_idx = leaves.len();
            leaves.push(ColumnMeta {
                name: el.name.clone(),
                file_col_idx: leaf_idx,
                physical_type: phys,
                logical_type: logical_type.clone(),
                type_length: el.type_length,
                max_def_level: cur_def,
                is_uint32,
                is_uint64,
            });
            leaf_max_rep.push(cur_rep);
            let leaf_node_idx = nodes.len();
            nodes.push(SchemaNode {
                kind: SchemaNodeKind::Leaf,
                name: el.name.clone(),
                def_level: cur_def,
                inner_def: 0,
                inner_rep: 0,
                leaf_lo: leaf_idx,
                leaf_hi: leaf_idx + 1,
                children: Vec::new(),
                logical_type,
            });
            let result_idx = if rep == RepetitionType::Repeated && !suppress_self {
                wrap_repeated(
                    &mut nodes,
                    &el.name,
                    leaf_node_idx,
                    cur_def,
                    cur_rep,
                    leaf_idx,
                    leaf_idx + 1,
                )
            } else {
                leaf_node_idx
            };
            nodes[parent_node_idx].children[slot] = result_idx;
            continue;
        }

        // Group node.
        let n_ch = usize::try_from(el.num_children.unwrap_or(0))
            .map_err(|_| ParquetError::Corrupt("negative SchemaElement num_children"))?;
        if n_ch > schema.len() - cursor {
            return Err(ParquetError::Corrupt(
                "SchemaElement num_children exceeds remaining schema",
            ));
        }
        let leaf_lo = leaves.len();
        let list_annot =
            el.logical_type == Some(ParquetLogicalType::List) || el.converted_type == Some(3);
        let map_annot = el.logical_type == Some(ParquetLogicalType::Map)
            || el.converted_type == Some(1)
            || el.converted_type == Some(2);
        if list_annot && map_annot {
            return Err(ParquetError::Corrupt(
                "SchemaElement cannot be both LIST and MAP",
            ));
        }

        // Standard Parquet LIST (3-level or 2-level backwards-compatibility rules).
        if list_annot && (rep != RepetitionType::Repeated || suppress_self) && n_ch == 1 {
            let rep_el = schema
                .get(cursor)
                .ok_or(ParquetError::Corrupt("truncated LIST schema"))?;
            if rep_el.repetition_type == Some(RepetitionType::Repeated) {
                let rep_def = cur_def
                    .checked_add(1)
                    .ok_or(ParquetError::Corrupt("definition level overflow"))?;
                let rep_rep = cur_rep
                    .checked_add(1)
                    .ok_or(ParquetError::Corrupt("repetition level overflow"))?;
                let is_tuple_name = rep_el.name.len() == el.name.len() + 6
                    && rep_el.name.starts_with(el.name.as_str())
                    && rep_el.name.ends_with("_tuple");
                let is_three_level = rep_el.physical_type.is_none()
                    && rep_el.num_children == Some(1)
                    && rep_el.name != "array"
                    && !is_tuple_name
                    && schema
                        .get(cursor + 1)
                        .is_none_or(|c| c.repetition_type != Some(RepetitionType::Repeated));
                if is_three_level {
                    cursor += 1;
                }
                let (c_def, c_rep) = if is_three_level {
                    (rep_def, rep_rep)
                } else {
                    (cur_def, cur_rep)
                };
                let node_idx = nodes.len();
                nodes.push(SchemaNode {
                    kind: SchemaNodeKind::List,
                    name: el.name.clone(),
                    def_level: cur_def,
                    inner_def: rep_def,
                    inner_rep: rep_rep,
                    leaf_lo,
                    leaf_hi: leaf_lo,
                    children: vec![0],
                    logical_type: LogicalType::Null,
                });
                stack.push(ParseFrame {
                    node_idx,
                    elem_idx,
                    parent_node_idx: Some(parent_node_idx),
                    parent_slot: slot,
                    next_child: 0,
                    n_children: 1,
                    child_def: c_def,
                    child_rep: c_rep,
                    cur_def,
                    cur_rep,
                    depth,
                    suppress_self_repeat: suppress_self,
                    child_suppress_repeat: !is_three_level,
                });
                continue;
            }
        }

        // Standard Parquet MAP (`MAP` / `MAP_KEY_VALUE` -> repeated `key_value` group with 1 or 2 children).
        if map_annot
            && (rep != RepetitionType::Repeated || suppress_self)
            && n_ch == 1
            && let Some(kv_el) = schema.get(cursor)
            && kv_el.physical_type.is_none()
            && kv_el.repetition_type == Some(RepetitionType::Repeated)
            && matches!(kv_el.num_children, Some(1 | 2))
        {
            cursor += 1;
            let kv_children = kv_el.num_children.unwrap() as usize;
            let kv_def = cur_def
                .checked_add(1)
                .ok_or(ParquetError::Corrupt("definition level overflow"))?;
            let kv_rep = cur_rep
                .checked_add(1)
                .ok_or(ParquetError::Corrupt("repetition level overflow"))?;
            let node_idx = nodes.len();
            nodes.push(SchemaNode {
                kind: SchemaNodeKind::Map,
                name: el.name.clone(),
                def_level: cur_def,
                inner_def: kv_def,
                inner_rep: kv_rep,
                leaf_lo,
                leaf_hi: leaf_lo,
                children: vec![0; kv_children],
                logical_type: LogicalType::Null,
            });
            stack.push(ParseFrame {
                node_idx,
                elem_idx,
                parent_node_idx: Some(parent_node_idx),
                parent_slot: slot,
                next_child: 0,
                n_children: kv_children,
                child_def: kv_def,
                child_rep: kv_rep,
                cur_def,
                cur_rep,
                depth,
                suppress_self_repeat: suppress_self,
                child_suppress_repeat: false,
            });
            continue;
        }

        // Struct group (optionally wrapped in `Repeated` when frame closes if `rep == Repeated`).
        let node_idx = nodes.len();
        nodes.push(SchemaNode {
            kind: SchemaNodeKind::Struct,
            name: el.name.clone(),
            def_level: cur_def,
            inner_def: 0,
            inner_rep: 0,
            leaf_lo,
            leaf_hi: leaf_lo,
            children: vec![0; n_ch],
            logical_type: LogicalType::Null,
        });
        stack.push(ParseFrame {
            node_idx,
            elem_idx,
            parent_node_idx: Some(parent_node_idx),
            parent_slot: slot,
            next_child: 0,
            n_children: n_ch,
            child_def: cur_def,
            child_rep: cur_rep,
            cur_def,
            cur_rep,
            depth,
            suppress_self_repeat: suppress_self,
            child_suppress_repeat: false,
        });
    }

    if cursor != schema.len() {
        return Err(ParquetError::Corrupt("trailing elements in Parquet schema"));
    }

    let top_schema = nodes[0]
        .children
        .iter()
        .map(|&cidx| {
            let n = &nodes[cidx];
            if n.kind == SchemaNodeKind::Leaf {
                leaves[n.leaf_lo].clone()
            } else {
                ColumnMeta {
                    name: n.name.clone(),
                    file_col_idx: n.leaf_lo,
                    physical_type: PhysicalType::ByteArray,
                    logical_type: n.logical_type.clone(),
                    type_length: None,
                    max_def_level: n.def_level,
                    is_uint32: false,
                    is_uint64: false,
                }
            }
        })
        .collect();

    Ok(SchemaTree {
        nodes,
        leaves,
        leaf_max_rep,
        top_schema,
        root: 0,
    })
}
