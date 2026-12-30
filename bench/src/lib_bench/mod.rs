//! In-process Rust library benchmark suites comparing `stury` against real external crates.

pub mod binary_sheet;
pub mod compression;
pub mod edit_diff;
pub mod json;
pub mod markup_config;
pub mod regex_schema;
pub mod storage;
pub mod tabular;

use std::path::Path;

use crate::model::{CaseRecord, ToolMeasurement};
use crate::timing::{BenchConfig, check_case_parity};

/// Known library benchmark suite names.
pub const ALL_SUITES: &[&str] = &[
    "json",
    "tabular",
    "markup_config",
    "binary_sheet",
    "compression",
    "regex_schema",
    "storage",
    "edit_diff",
];

/// Run all selected library suites (empty slice = all suites).
pub fn run_suites(
    fixtures_dir: &Path,
    selected: &[String],
    cfg: BenchConfig,
) -> Result<Vec<CaseRecord>, String> {
    let want = |name: &str| {
        selected.is_empty()
            || selected
                .iter()
                .any(|s| s.eq_ignore_ascii_case(name) || s.eq_ignore_ascii_case("all"))
    };

    let mut cases = Vec::new();
    if want("json") {
        eprintln!("[lib] running suite: json");
        cases.extend(json::run(fixtures_dir, cfg)?);
    }
    if want("tabular") {
        eprintln!("[lib] running suite: tabular");
        cases.extend(tabular::run(fixtures_dir, cfg)?);
    }
    if want("markup_config") {
        eprintln!("[lib] running suite: markup_config");
        cases.extend(markup_config::run(fixtures_dir, cfg)?);
    }
    if want("binary_sheet") {
        eprintln!("[lib] running suite: binary_sheet");
        cases.extend(binary_sheet::run(fixtures_dir, cfg)?);
    }
    if want("compression") {
        eprintln!("[lib] running suite: compression");
        cases.extend(compression::run(fixtures_dir, cfg)?);
    }
    if want("regex_schema") {
        eprintln!("[lib] running suite: regex_schema");
        cases.extend(regex_schema::run(fixtures_dir, cfg)?);
    }
    if want("storage") {
        eprintln!("[lib] running suite: storage");
        cases.extend(storage::run(fixtures_dir, cfg)?);
    }
    if want("edit_diff") {
        eprintln!("[lib] running suite: edit_diff");
        cases.extend(edit_diff::run(fixtures_dir, cfg)?);
    }
    Ok(cases)
}

pub(super) fn compile_proto_message(
    file_name: &str,
    proto_src: &str,
    msg_name: &str,
) -> Result<prost_reflect::MessageDescriptor, String> {
    struct InMemoryResolver {
        name: String,
        source: String,
    }
    impl protox::file::FileResolver for InMemoryResolver {
        fn open_file(&self, name: &str) -> Result<protox::file::File, protox::Error> {
            if name == self.name {
                protox::file::File::from_source(name, &self.source)
            } else {
                Err(protox::Error::file_not_found(name))
            }
        }
    }
    let mut compiler = protox::Compiler::with_file_resolver(InMemoryResolver {
        name: file_name.to_owned(),
        source: proto_src.to_owned(),
    });
    compiler
        .open_file(file_name)
        .map_err(|e| format!("protox compile {file_name}: {e}"))?;
    compiler
        .descriptor_pool()
        .get_message_by_name(msg_name)
        .ok_or_else(|| format!("protox missing message `{msg_name}`"))
}

pub(super) fn tape_object_field_array_len(tape: &stury::model::TreeTape<'_>, key: &[u8]) -> u64 {
    let nodes = tape.nodes();
    if nodes.is_empty() || nodes[0].kind() != Some(stury::model::NodeKind::Object) {
        return 0;
    }
    let end = tape.next_sibling(0);
    let mut idx = 1usize;
    while idx < end {
        let val_idx = idx + 1;
        if val_idx >= end {
            break;
        }
        if tape.raw_bytes(nodes[idx]) == Some(key) {
            return tape.container_len(val_idx as u32).unwrap_or(0) as u64;
        }
        idx = tape.next_sibling(val_idx);
    }
    0
}

pub(super) fn push_case(
    cases: &mut Vec<CaseRecord>,
    suite: &str,
    case_id: impl Into<String>,
    description: impl Into<String>,
    input_bytes: u64,
    entries: Vec<ToolMeasurement>,
) {
    push_case_note(
        cases,
        suite,
        case_id,
        description,
        input_bytes,
        None,
        entries,
    );
}

pub(super) fn push_case_note(
    cases: &mut Vec<CaseRecord>,
    suite: &str,
    case_id: impl Into<String>,
    description: impl Into<String>,
    input_bytes: u64,
    extra_note: Option<&str>,
    entries: Vec<ToolMeasurement>,
) {
    let parity = check_case_parity(&entries);
    cases.push(CaseRecord {
        suite: suite.to_owned(),
        case_id: case_id.into(),
        description: description.into(),
        input_bytes,
        parity,
        extra_note: extra_note.map(str::to_owned),
        entries,
    });
}

pub(super) fn fnv1a(bytes: &[u8]) -> u64 {
    let mut h = 0xcbf2_9ce4_8422_2325u64;
    for &b in bytes {
        h ^= u64::from(b);
        h = h.wrapping_mul(0x0100_0000_01b3);
    }
    h
}
