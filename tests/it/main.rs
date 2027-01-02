//! Consolidated integration test harness for `stury`.
//!
//! All standard integration test suites live as submodules of this single binary so Cargo links
//! `libstury.rlib` once instead of 32 separate times. Raw `mmap`/`mprotect(PROT_NONE)` SIMD
//! guard-page tests remain isolated in `tests/guard_page.rs` (they provoke SIGSEGV on bounds
//! violations and are excluded from AddressSanitizer runs).

#[path = "../common/mod.rs"]
mod common;

#[cfg(all(feature = "cli", feature = "cst", feature = "schema-tools"))]
mod anonymize_synth;

#[cfg(all(
    feature = "std",
    feature = "fmt-avro",
    feature = "fmt-parquet",
    feature = "fmt-csv",
    feature = "query-core",
    feature = "cli"
))]
mod avro_conformance;

#[cfg(all(
    feature = "std",
    feature = "fmt-binary",
    feature = "fmt-arrow",
    feature = "query-core"
))]
mod binary_arrow_conformance;

#[cfg(feature = "cli")]
mod cli_config_ci;

#[cfg(feature = "cli")]
mod cli_conformance;

#[cfg(feature = "cli")]
mod cli_follow_window;

#[cfg(feature = "cli")]
mod cli_interactive_serve;

#[cfg(feature = "cli")]
mod cli_lsp;

#[cfg(feature = "cli")]
mod cli_merge_git;

#[cfg(feature = "cli")]
mod cli_end_to_end;

#[cfg(all(feature = "fmt-config", feature = "fmt-json"))]
mod config_kv_lua_conformance;

#[cfg(all(feature = "std", feature = "fmt-json"))]
mod conformance;

#[cfg(all(
    feature = "std",
    feature = "cst",
    feature = "fmt-json",
    feature = "fmt-yaml",
    feature = "fmt-xml",
    feature = "fmt-parquet",
    feature = "query-core"
))]
mod corpus_replay;

#[cfg(all(feature = "cst", feature = "fmt-json"))]
mod cst_jsonc;

#[cfg(all(feature = "cst", feature = "fmt-xml"))]
mod cst_xml;

#[cfg(all(feature = "cst", feature = "fmt-yaml"))]
mod cst_yaml;

#[cfg(all(feature = "std", feature = "fmt-csv"))]
mod csv_conformance;

#[cfg(all(feature = "std", feature = "dbsty"))]
mod dbsty_multiprocess;

#[cfg(any(feature = "derive", feature = "serde"))]
mod derive_conformance;

#[cfg(all(feature = "std", feature = "fmt-json", feature = "query-core"))]
mod dialect_conformance;

#[cfg(all(
    feature = "cst",
    feature = "__columnar",
    feature = "fmt-json",
    feature = "fmt-yaml",
    feature = "fmt-xml"
))]
mod diff_merge_conformance;

#[cfg(all(
    feature = "std",
    feature = "fmt-csv",
    feature = "fmt-parquet",
    feature = "query-core"
))]
mod engine_conformance;

#[cfg(feature = "fmt-html")]
mod html_conformance;

#[cfg(all(
    feature = "std",
    feature = "query-core",
    feature = "fmt-csv",
    feature = "fmt-parquet"
))]
mod join_conformance;

#[cfg(all(feature = "std", feature = "query-core", feature = "fmt-json"))]
mod jq_conformance;

#[cfg(feature = "std")]
mod scan_util;

#[cfg(feature = "std")]
mod layers;

#[cfg(all(feature = "std", feature = "fmt-logfmt"))]
mod logfmt_conformance;

#[cfg(all(
    feature = "cst",
    feature = "fmt-json",
    feature = "fmt-xml",
    feature = "query-nav"
))]
mod nav_conformance;

#[cfg(all(
    feature = "std",
    feature = "cst",
    feature = "schema",
    feature = "fmt-json",
    feature = "fmt-yaml",
    feature = "fmt-xml",
    feature = "fmt-html",
    feature = "fmt-csv",
    feature = "fmt-config",
    feature = "fmt-binary",
    feature = "fmt-sheet",
    feature = "fmt-sty",
    feature = "query-nav",
    feature = "__regex"
))]
mod adversarial_corpus;

#[cfg(all(
    feature = "std",
    feature = "fmt-orc",
    feature = "fmt-parquet",
    feature = "fmt-avro",
    feature = "fmt-csv",
    feature = "query-core",
    feature = "cli"
))]
mod orc_conformance;

#[cfg(all(feature = "std", feature = "fmt-parquet"))]
mod parquet_conformance;

#[cfg(feature = "query-peg")]
mod peg_conformance;

#[cfg(all(feature = "std", feature = "fmt-protobuf"))]
mod protobuf_conformance;

#[cfg(feature = "fmt-sheet")]
mod sheet_conformance;

#[cfg(all(
    feature = "cli",
    feature = "schema",
    feature = "cst",
    feature = "fmt-json",
    feature = "fmt-xml",
    feature = "fmt-yaml",
    feature = "fmt-csv"
))]
mod schema_conformance;

#[cfg(all(
    feature = "query-core",
    feature = "cst",
    feature = "fmt-json",
    feature = "fmt-yaml",
    feature = "fmt-xml"
))]
mod sq_conformance;

#[cfg(all(feature = "std", feature = "query-core"))]
mod sql_conformance;

#[cfg(all(feature = "std", feature = "query-core"))]
mod sql_cte_asof_range;

#[cfg(all(
    feature = "cli",
    feature = "fmt-parquet",
    feature = "fmt-arrow",
    feature = "fmt-csv",
    feature = "fmt-json"
))]
mod sql_hive_globs;

#[cfg(all(
    feature = "cli",
    feature = "fmt-parquet",
    feature = "fmt-csv",
    feature = "fmt-json",
    feature = "fmt-yaml",
    feature = "fmt-config",
    feature = "fmt-markdown",
    feature = "fmt-sheet",
    feature = "fmt-sqlite",
    feature = "fmt-protobuf",
    feature = "fmt-logfmt",
    feature = "io-gzip",
    feature = "io-zstd"
))]
mod sql_table_funcs;

#[cfg(all(
    feature = "std",
    feature = "fmt-sqlite",
    feature = "fmt-csv",
    feature = "query-core"
))]
mod sqlite_conformance;

#[cfg(all(feature = "std", feature = "fmt-sty"))]
mod sty_conformance;

#[cfg(all(feature = "std", feature = "fmt-markdown"))]
mod markdown_conformance;

#[cfg(feature = "std")]
mod canonical_primitives;

#[cfg(all(
    feature = "std",
    feature = "fmt-config",
    feature = "fmt-json",
    feature = "__columnar"
))]
mod toml_hcl_conformance;

#[cfg(all(
    feature = "std",
    feature = "fmt-json",
    feature = "fmt-yaml",
    feature = "fmt-xml",
    feature = "fmt-parquet"
))]
mod writers_conformance;

#[cfg(all(feature = "cst", feature = "fmt-xml"))]
mod xml_conformance;

#[cfg(all(feature = "cst", feature = "fmt-yaml", feature = "fmt-xml"))]
mod yaml_conformance;

#[cfg(all(
    feature = "std",
    feature = "cst",
    feature = "fmt-json",
    feature = "fmt-csv",
    feature = "fmt-yaml",
    feature = "fmt-config",
    feature = "fmt-markdown",
    feature = "fmt-sqlite",
    feature = "fmt-orc",
    feature = "fmt-avro",
    feature = "fmt-protobuf"
))]
mod wild_corpus;

#[cfg(all(
    feature = "std",
    feature = "cst",
    feature = "fmt-json",
    feature = "query-core",
    feature = "schema-validate",
    feature = "dbsty"
))]
mod api_stability;
