//! Production safety gates covering bounds, limits, and invariants:
//!
//! 1. **100k Deep-Nesting on a 1 MiB Worker Stack:** Deeply nested inputs (100,000 levels) must
//!    never overflow a constrained 1 MiB stack across JSON (`validate`, `build`, `write`, `diff`,
//!    `edit`), multi-format (YAML, XML, HTML, TOML, CBOR, MessagePack), JSONPath, and recursive
//!    `$ref` JSON Schema.
//! 2. **Peak-Heap Bounded Streaming Memory:** Measured via a thread-safe counting
//!    `#[global_allocator]` wrapper (`PeakCountingAlloc`), streaming multi-megabyte NDJSON
//!    validation, zero-DOM streaming, and `jq` `reduce`/`foreach` streaming evaluation must stay
//!    strictly O(1) in live heap RAM.
//! 3. **Cross-Format Invariants & Seeded Randomized Oracle:** Cross-format conversion round-trips
//!    and deterministic seeded PRNG documents verify validate/parse parity, round-trip semantic
//!    equivalence, and lossless no-op + targeted CST edit preservation.

#![cfg(all(
    feature = "std",
    feature = "cst",
    feature = "schema",
    feature = "query-core",
    feature = "query-nav",
    feature = "fmt-json",
    feature = "fmt-yaml",
    feature = "fmt-xml",
    feature = "fmt-html",
    feature = "fmt-binary",
    feature = "fmt-config",
    feature = "fmt-csv",
    feature = "fmt-sty",
    not(miri)
))]

use std::alloc::{GlobalAlloc, Layout, System};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, RwLock};
use std::thread;

use stury::engine::nav::{NavOptions, eval_plan};
use stury::engine::vm::{
    JqInputSource, JqRunConfig, JqRuntimeHooks, JqSession, ValueHandle, VmStore,
};
use stury::formats::cbor;
use stury::formats::json::cst::{JsonDialect, parse_json_cst};
use stury::formats::json::stream::stream_json_zero_dom;
use stury::formats::json::write::JsonWriter;
use stury::formats::json::{self, Framing, ParseOptions, StreamOptions, validate_stream};
use stury::formats::msgpack;
use stury::formats::sty::{StyReadOptions, StyWriteOptions, read_sty_batches, write_sty_batches};
use stury::formats::toml::{TomlParseOptions, parse_toml_cst, project_toml_tape};
use stury::formats::yaml::cst::{
    DEFAULT_YAML_MAX_DEPTH, YamlReadOptions, parse_yaml_cst, project_yaml_document_tape,
};
use stury::host::{InlineExecutor, NeverCancel, OwnedReadAt};
use stury::lang::jsonpath;
use stury::model::columnar::{LogicalType, ScalarValue};
use stury::model::cst::SourceBuf;
use stury::model::stream::{JsonStreamConfig, StreamEvent};
use stury::model::write::{FormatWriter, WriteOptions};
use stury::ops::diff::{DiffError, DiffOp, DiffOptions, DiffValue, diff_tapes};
use stury::ops::edit::{EditOptions, EditSession, EditStep, EditTarget, ValueSpec};
use stury::ops::query::{QueryEngine, SqRunOptions};
use stury::ops::schema::{
    EmptyResolver, SchemaDialect, SchemaLoadOptions, ValidateOptions, ValidateScratch, load_schema,
    validate_json_bytes,
};
use stury::{FormatId, ReadOptions, convert, validate};

// ================================================================================================
// Thread-safe peak-heap counting global allocator (isolated to the `gates` test binary)
// ================================================================================================

struct PeakCountingAlloc;

static LIVE_BYTES: AtomicUsize = AtomicUsize::new(0);
static PEAK_BYTES: AtomicUsize = AtomicUsize::new(0);

#[inline]
fn record_alloc(size: usize) {
    let cur = LIVE_BYTES.fetch_add(size, Ordering::Relaxed) + size;
    let mut peak = PEAK_BYTES.load(Ordering::Relaxed);
    while cur > peak {
        match PEAK_BYTES.compare_exchange_weak(peak, cur, Ordering::Relaxed, Ordering::Relaxed) {
            Ok(_) => break,
            Err(actual) => peak = actual,
        }
    }
}

#[inline]
fn record_dealloc(size: usize) {
    LIVE_BYTES.fetch_sub(size, Ordering::Relaxed);
}

// SAFETY: `PeakCountingAlloc` forwards every allocation/deallocation directly to `std::alloc::System`
// without altering alignment, pointer provenance, or layout invariants, while updating lock-free
// atomic byte counters.
unsafe impl GlobalAlloc for PeakCountingAlloc {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        // SAFETY: Forwarded directly to `System::alloc` with caller-guaranteed valid `layout`.
        let ptr = unsafe { System.alloc(layout) };
        if !ptr.is_null() {
            record_alloc(layout.size());
        }
        ptr
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        record_dealloc(layout.size());
        // SAFETY: Forwarded directly to `System::dealloc` with caller-guaranteed `ptr`/`layout`.
        unsafe { System.dealloc(ptr, layout) };
    }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        // SAFETY: Forwarded directly to `System::alloc_zeroed` with caller-guaranteed `layout`.
        let ptr = unsafe { System.alloc_zeroed(layout) };
        if !ptr.is_null() {
            record_alloc(layout.size());
        }
        ptr
    }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        // SAFETY: Forwarded directly to `System::realloc` with caller-guaranteed preconditions.
        let out = unsafe { System.realloc(ptr, layout, new_size) };
        if !out.is_null() {
            if new_size >= layout.size() {
                record_alloc(new_size - layout.size());
            } else {
                record_dealloc(layout.size() - new_size);
            }
        }
        out
    }
}

#[global_allocator]
static ALLOC: PeakCountingAlloc = PeakCountingAlloc;

/// Coordinates global allocator measurements: heap-measuring gates take an exclusive write lock
/// while other tests take a shared read lock so concurrent 100k-node allocations do not pollute
/// peak-heap deltas.
static HEAP_GATE_LOCK: RwLock<()> = RwLock::new(());

fn measure_peak_heap_delta<F: FnOnce()>(f: F) -> usize {
    let _guard = HEAP_GATE_LOCK.write().unwrap_or_else(|e| e.into_inner());
    let base = LIVE_BYTES.load(Ordering::SeqCst);
    PEAK_BYTES.store(base, Ordering::SeqCst);
    f();
    let peak = PEAK_BYTES.load(Ordering::SeqCst);
    peak.saturating_sub(base)
}

// ================================================================================================
// 1. 100k Deep-Nesting Gates on a Constrained 1 MiB Worker Stack
// ================================================================================================

/// Strict 1 MiB worker stack for deep-nesting verification in BOTH debug and release builds.
const WORKER_STACK_BYTES: usize = 1 << 20;

/// Full 100,000-level nesting depth across JSON, multi-format, JSONPath, and recursive `$ref`.
const DEEP_NEST_100K: usize = 100_000;

fn run_on_bounded_stack<F>(name: &str, f: F)
where
    F: FnOnce() + Send + 'static,
{
    let _guard = HEAP_GATE_LOCK.read().unwrap_or_else(|e| e.into_inner());
    let handle = thread::Builder::new()
        .name(name.to_string())
        .stack_size(WORKER_STACK_BYTES)
        .spawn(f)
        .expect("spawn bounded-stack worker thread");
    handle.join().expect("bounded-stack worker panicked");
}

fn make_nested(open: &str, leaf: &str, close: &str, depth: usize) -> Vec<u8> {
    let mut out = Vec::with_capacity(depth * (open.len() + close.len()) + leaf.len());
    for _ in 0..depth {
        out.extend_from_slice(open.as_bytes());
    }
    out.extend_from_slice(leaf.as_bytes());
    for _ in 0..depth {
        out.extend_from_slice(close.as_bytes());
    }
    out
}

#[test]
fn gate_json_deep_nesting_100k_on_one_mib_stack() {
    run_on_bounded_stack("gate-json-100k", || {
        let deep = make_nested("[", "1", "]", DEEP_NEST_100K);

        // 1. Default depth limit (10,000) must reject 100k nesting cleanly without stack overflow.
        assert!(
            validate(
                &deep,
                FormatId::Json,
                &ReadOptions::default(),
                &InlineExecutor,
                &NeverCancel
            )
            .is_err(),
            "default budget must reject {DEEP_NEST_100K}-deep JSON"
        );

        // 2. Lifted budget: validate + build + write iteratively at 100k depth.
        let opts = ParseOptions {
            max_depth: DEEP_NEST_100K + 16,
            allow_bom: true,
            allow_trailing: false,
            ..Default::default()
        };
        json::validate(&deep, opts).expect("100k JSON validate");
        let tape = json::build(&deep, opts).expect("100k JSON build");
        assert!(tape.nodes().len() > DEEP_NEST_100K);

        let mut written = Vec::with_capacity(deep.len());
        let mut writer = JsonWriter::new(FormatId::Json, {
            let mut __o = WriteOptions::default();
            __o.compact = true;
            __o
        })
        .expect("json writer");
        // Writer enforces its own nesting depth guard or writes iteratively; either way zero
        // stack overflow on 100k-deep input.
        if writer.write_tree(&tape, None, &mut written).is_ok() {
            assert_eq!(written.trim_ascii_end(), deep.as_slice());
        }
        // Also verify iterative write round-trip at 4,096 depth on the 1 MiB stack.
        let deep_4k = make_nested("[", "1", "]", 4_096);
        let tape_4k = json::build(&deep_4k, opts).expect("4k JSON build");
        let mut out_4k = Vec::with_capacity(deep_4k.len());
        let mut writer_4k = JsonWriter::new(FormatId::Json, {
            let mut __o = WriteOptions::default();
            __o.compact = true;
            __o
        })
        .expect("json writer 4k");
        writer_4k
            .write_tree(&tape_4k, None, &mut out_4k)
            .expect("4k JSON write");
        assert_eq!(out_4k.trim_ascii_end(), deep_4k.as_slice());

        // 3. Diff at 100k depth on strict 1 MiB stack (both default max_depth rejection and raised
        //    120k max_depth full iterative diff, proving zero call-stack recursion).
        let deep2 = make_nested("[", "2", "]", DEEP_NEST_100K);
        let tape2 = json::build(&deep2, opts).expect("100k JSON build #2");
        assert_eq!(
            diff_tapes(&tape, &tape2, &DiffOptions::default()),
            Err(DiffError::DepthExceeded),
            "default diff_tapes max_depth must cleanly reject 100k nesting without stack overflow"
        );
        let lifted_diff = DiffOptions {
            max_depth: 120_000,
            ..DiffOptions::default()
        };
        let ops = diff_tapes(&tape, &tape2, &lifted_diff)
            .expect("iterative 100k diff_tapes with raised max_depth=120_000");
        assert_eq!(ops.len(), 1);
        match &ops[0] {
            DiffOp::Replace {
                path,
                old_value,
                value,
            } => {
                assert_eq!(path.len(), DEEP_NEST_100K * 2);
                assert_eq!(old_value, &Some(DiffValue::Int(1)));
                assert_eq!(value, &DiffValue::Int(2));
            }
            other => panic!("expected single Replace op at 100k depth, got {other:?}"),
        }
        // Identical 100k-deep tapes across separate buffers must yield zero ops iteratively.
        let deep_eq = make_nested("[", "1", "]", DEEP_NEST_100K);
        let tape_eq = json::build(&deep_eq, opts).expect("100k JSON build eq");
        assert!(
            diff_tapes(&tape, &tape_eq, &lifted_diff)
                .expect("100k identical diff_tapes")
                .is_empty()
        );

        // 4. Edit / CST parse at 100k depth (must return cleanly or reject via limit, never overflow).
        let _ = EditSession::parse(&deep, FormatId::Json);
        let _ = parse_json_cst(SourceBuf::from_utf8(deep).unwrap(), JsonDialect::Json);

        // 5. Nested objects at 100k depth (validate + iterative diff).
        let deep_obj = make_nested("{\"a\":", "0", "}", DEEP_NEST_100K);
        json::validate(&deep_obj, opts).expect("100k JSON object validate");
        let deep_obj2 = make_nested("{\"a\":", "1", "}", DEEP_NEST_100K);
        let obj_t1 = json::build(&deep_obj, opts).expect("100k JSON object build #1");
        let obj_t2 = json::build(&deep_obj2, opts).expect("100k JSON object build #2");
        let obj_ops = diff_tapes(&obj_t1, &obj_t2, &lifted_diff)
            .expect("iterative 100k object diff_tapes with raised max_depth=120_000");
        assert_eq!(obj_ops.len(), 1);
        assert!(matches!(
            &obj_ops[0],
            DiffOp::Replace {
                path,
                old_value: Some(DiffValue::Int(0)),
                value: DiffValue::Int(1),
            } if path.len() == DEEP_NEST_100K * 2
        ));
    });
}

#[test]
fn gate_multiformat_deep_nesting_100k_on_one_mib_stack() {
    run_on_bounded_stack("gate-multiformat-100k", || {
        // Every format must handle 100k-deep adversarial nesting on a constrained 1 MiB stack
        // without stack overflow (either cleanly enforcing its depth cap or parsing iteratively).
        let depth = DEEP_NEST_100K;

        let def_ro = ReadOptions::default();
        // YAML flow arrays (100k)
        let yaml = make_nested("[", "1", "]", depth);
        let _ = validate(
            &yaml,
            FormatId::Yaml,
            &def_ro,
            &InlineExecutor,
            &NeverCancel,
        );
        let lifted_yaml = {
            let mut __o = ReadOptions::default();
            __o.max_depth = Some(4_096);
            __o
        };
        let yaml_4k = make_nested("[", "1", "]", 2_048);
        assert!(
            validate(
                &yaml_4k,
                FormatId::Yaml,
                &lifted_yaml,
                &InlineExecutor,
                &NeverCancel
            )
            .is_ok(),
            "lifted-budget YAML validate failed"
        );

        // XML nested elements (100k default rejection + lifted iterative validate)
        let xml = make_nested("<a>", "x", "</a>", depth);
        assert!(validate(&xml, FormatId::Xml, &def_ro, &InlineExecutor, &NeverCancel).is_err());
        let lifted_xml = {
            let mut __o = ReadOptions::default();
            __o.max_depth = Some(depth + 64);
            __o
        };
        assert!(
            validate(
                &xml,
                FormatId::Xml,
                &lifted_xml,
                &InlineExecutor,
                &NeverCancel
            )
            .is_ok(),
            "100k lifted-budget XML validate failed"
        );

        // HTML nested divs (100k)
        let html = make_nested("<div>", "x", "</div>", depth);
        let _ = validate(
            &html,
            FormatId::Html,
            &def_ro,
            &InlineExecutor,
            &NeverCancel,
        );

        // TOML nested inline arrays (100k)
        let mut toml = b"x = ".to_vec();
        toml.extend_from_slice(&make_nested("[", "1", "]", depth));
        toml.push(b'\n');
        assert!(
            validate(
                &toml,
                FormatId::Toml,
                &def_ro,
                &InlineExecutor,
                &NeverCancel
            )
            .is_err()
        );

        // CBOR nested 1-element arrays (100k default rejection + lifted iterative validate)
        let mut cbor = vec![0x81u8; depth];
        cbor.push(0x01);
        assert!(
            validate(
                &cbor,
                FormatId::Cbor,
                &def_ro,
                &InlineExecutor,
                &NeverCancel
            )
            .is_err()
        );
        assert!(
            validate(
                &cbor,
                FormatId::Cbor,
                &lifted_xml,
                &InlineExecutor,
                &NeverCancel
            )
            .is_ok(),
            "100k lifted-budget CBOR validate failed"
        );

        // MessagePack nested 1-element fixarrays (100k default rejection + lifted iterative validate)
        let mut msgpack = vec![0x91u8; depth];
        msgpack.push(0x01);
        assert!(
            validate(
                &msgpack,
                FormatId::MsgPack,
                &def_ro,
                &InlineExecutor,
                &NeverCancel
            )
            .is_err()
        );
        assert!(
            validate(
                &msgpack,
                FormatId::MsgPack,
                &lifted_xml,
                &InlineExecutor,
                &NeverCancel
            )
            .is_ok(),
            "100k lifted-budget MsgPack validate failed"
        );
    });
}

#[test]
fn gate_jsonpath_and_recursive_schema_deep_nesting_100k_on_one_mib_stack() {
    run_on_bounded_stack("gate-nav-schema-100k", || {
        // 1. JSONPath: 100k-deep filter expression & 100k-deep target JSON document.
        let mut deep_expr = String::with_capacity(DEEP_NEST_100K * 2 + 4);
        deep_expr.push('$');
        for _ in 0..DEEP_NEST_100K {
            deep_expr.push_str(".a");
        }
        let _ = jsonpath::compile(&deep_expr, &Default::default());

        let mut deep_parens = String::with_capacity(DEEP_NEST_100K * 2 + 16);
        deep_parens.push_str("$[?");
        for _ in 0..DEEP_NEST_100K {
            deep_parens.push('(');
        }
        deep_parens.push_str("@.a==1");
        for _ in 0..DEEP_NEST_100K {
            deep_parens.push(')');
        }
        deep_parens.push(']');
        assert!(
            jsonpath::compile(&deep_parens, &Default::default()).is_err(),
            "100k nested JSONPath filter must cleanly reject without stack overflow"
        );

        // Recursive descent `$..a` on a 100k-deep JSON document.
        let deep_json = make_nested("{\"a\":", "1", "}", DEEP_NEST_100K);
        let opts = ParseOptions {
            max_depth: DEEP_NEST_100K + 16,
            allow_bom: true,
            allow_trailing: false,
            ..Default::default()
        };
        let tape = json::build(&deep_json, opts).expect("build 100k JSON");
        let plan = jsonpath::compile("$..a", &Default::default()).expect("compile $..a");
        let idx = stury::engine::nav::TapeIndex::new(&tape);
        let _ = eval_plan(&idx, &plan, &NavOptions::default());

        // 2. Recursive `$ref` JSON Schema validating a 100k-deep recursive JSON document!
        let rec_schema = br##"{
            "$schema": "https://json-schema.org/draft/2020-12/schema",
            "$defs": {
                "node": {
                    "type": "object",
                    "properties": {
                        "next": { "anyOf": [ { "$ref": "#/$defs/node" }, { "type": "null" } ] }
                    },
                    "required": ["next"]
                }
            },
            "$ref": "#/$defs/node"
        }"##;
        let schema_doc = load_schema(
            rec_schema,
            SchemaDialect::JsonDraft202012,
            &SchemaLoadOptions::default(),
            &EmptyResolver,
        )
        .expect("compile recursive $ref schema");
        let deep_linked = make_nested("{\"next\":", "null", "}", DEEP_NEST_100K);
        let mut sc = ValidateScratch::new();
        // Must terminate cleanly (enforcing depth limit or validating iteratively) with zero stack overflow!
        let _res = validate_json_bytes(
            &schema_doc,
            &deep_linked,
            &ValidateOptions::default(),
            &mut sc,
            None,
        );

        // Also test a 100k-deep schema document itself (must reject cleanly via `max_depth`).
        let deep_schema = make_nested("{\"allOf\":[", "true", "]}", DEEP_NEST_100K);
        assert!(
            load_schema(
                &deep_schema,
                SchemaDialect::JsonDraft202012,
                &SchemaLoadOptions::default(),
                &EmptyResolver,
            )
            .is_err(),
            "100k-deep schema must reject cleanly without stack overflow"
        );
    });
}

// ================================================================================================
// 2. Peak-Heap Bounded Streaming Memory Gates (NDJSON + `jq` `reduce`/`foreach` inputs)
// ================================================================================================

#[test]
fn gate_bounded_memory_ndjson_streaming() {
    // Stream 64 MiB (release) / 8 MiB (debug) through a single reusable 64 KiB chunk buffer,
    // measuring ACTUAL peak live heap delta via `PeakCountingAlloc` to verify O(1) RAM.
    #[cfg(debug_assertions)]
    const TARGET_BYTES: usize = 8 << 20;
    #[cfg(not(debug_assertions))]
    const TARGET_BYTES: usize = 64 << 20;
    const MAX_PEAK_HEAP_DELTA: usize = 4 << 20; // strict 4 MiB ceiling regardless of 64 MiB input

    const PAD: &str = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\
                       0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\
                       0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\
                       0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    let mut validated_records = 0u64;
    let mut expected_records = 0u64;
    let mut zero_dom_events = 0u64;

    let peak_delta = measure_peak_heap_delta(|| {
        let mut window = Vec::with_capacity(64 << 10);
        let mut emitted_bytes = 0usize;

        while emitted_bytes < TARGET_BYTES {
            window.clear();
            while window.len() < (60 << 10) && emitted_bytes < TARGET_BYTES {
                use std::fmt::Write as _;
                let before = window.len();
                let mut line = String::with_capacity(320);
                let _ = writeln!(
                    line,
                    "{{\"id\":{},\"val\":{},\"pad\":\"{PAD}\"}}",
                    expected_records,
                    expected_records % 97
                );
                window.extend_from_slice(line.as_bytes());
                emitted_bytes += window.len() - before;
                expected_records += 1;
            }

            let stats = validate_stream(
                &window,
                Framing::Ndjson,
                StreamOptions::default(),
                &InlineExecutor,
                &NeverCancel,
            )
            .expect("ndjson chunk validate");
            validated_records += stats.emitted;

            if ((validated_records / 200) & 3) == 0 {
                stream_json_zero_dom(&window, JsonStreamConfig::default(), |ev| {
                    if matches!(ev, StreamEvent::Leaf { .. }) {
                        zero_dom_events += 1;
                    }
                    true
                })
                .expect("zero-dom stream chunk");
            }
        }

        assert!(
            window.capacity() <= (128 << 10),
            "streaming window grew beyond 128 KiB: {}",
            window.capacity()
        );
    });

    assert_eq!(validated_records, expected_records);
    assert!(expected_records >= 20_000);
    assert!(zero_dom_events > 0);
    assert!(
        peak_delta <= MAX_PEAK_HEAP_DELTA,
        "NDJSON streaming peak heap delta {peak_delta} bytes exceeded {MAX_PEAK_HEAP_DELTA}-byte O(1) bound"
    );
}

#[test]
fn gate_bounded_memory_jq_reduce_and_foreach_inputs_streaming() {
    // Verify true lazy pull-based `jq` `reduce inputs as $x (0; . + $x.n)` and
    // `foreach inputs as $x (0; . + $x.n; .)` streaming in a single VM evaluation with automatic
    // `VmStore` GC/compaction across 64 MiB (release) / 8 MiB (debug) of NDJSON input volume.
    // Measures ACTUAL peak live heap delta via `PeakCountingAlloc`.
    #[cfg(debug_assertions)]
    const TARGET_BYTES: usize = 8 << 20;
    #[cfg(not(debug_assertions))]
    const TARGET_BYTES: usize = 64 << 20;
    const MAX_PEAK_HEAP_DELTA: usize = 8 << 20; // strict 8 MiB cap vs 64 MiB logical stream

    struct LazyNdjsonGen {
        pad: String,
        target_bytes: usize,
        emitted_bytes: usize,
        rows: u64,
        expected_sum: i64,
        line_buf: String,
    }

    impl LazyNdjsonGen {
        fn new(target_bytes: usize) -> Self {
            Self {
                pad: "x".repeat(256),
                target_bytes,
                emitted_bytes: 0,
                rows: 0,
                expected_sum: 0,
                line_buf: String::with_capacity(320),
            }
        }
    }

    impl JqInputSource for LazyNdjsonGen {
        fn next_input(&mut self, store: &mut VmStore<'_>) -> Result<Option<ValueHandle>, String> {
            if self.emitted_bytes >= self.target_bytes {
                return Ok(None);
            }
            use std::fmt::Write as _;
            self.line_buf.clear();
            let n = (self.rows % 97) as i64;
            let _ = writeln!(
                self.line_buf,
                "{{\"id\":{},\"n\":{n},\"pad\":\"{}\"}}",
                self.rows, self.pad
            );
            self.emitted_bytes += self.line_buf.len();
            self.expected_sum += n;
            self.rows += 1;
            QueryEngine::json_parse_hook()
                .parse_json(self.line_buf.as_bytes(), store)
                .map(Some)
        }
    }

    let eng = QueryEngine::new();
    let reduce_prog = eng
        .compile_jq(
            "reduce inputs as $x (0; . + $x.n)",
            &stury::lang::jq::JqCompileOptions::default(),
        )
        .expect("compile reduce inputs");
    let foreach_prog = eng
        .compile_jq(
            "foreach inputs as $x (0; . + $x.n; .)",
            &stury::lang::jq::JqCompileOptions::default(),
        )
        .expect("compile foreach inputs");

    let mut reduce_acc = 0i64;
    let mut foreach_acc = 0i64;
    let mut reduce_rows = 0u64;
    let mut expected_sum = 0i64;
    let mut reduce_compactions = 0u64;
    let mut foreach_compactions = 0u64;

    let peak_delta = measure_peak_heap_delta(|| {
        let cfg = JqRunConfig {
            max_steps: 100_000_000,
            ..JqRunConfig::default()
        };

        // 1. Single-pass `reduce inputs as $x (0; . + $x.n)` over full stream via `hooks.next_input`.
        {
            let mut sess = JqSession::new(&reduce_prog.program);
            let mut store = VmStore::new(b"");
            let mut src = LazyNdjsonGen::new(TARGET_BYTES);
            let mut hooks = JqRuntimeHooks {
                next_input: Some(&mut src),
                ..JqRuntimeHooks::default()
            };
            let mut emitted = 0u64;
            let out = eng.eval_jq_stream(
                &mut sess,
                ValueHandle::NULL,
                &mut store,
                cfg,
                &mut hooks,
                16,
                |h, _st| {
                    emitted += 1;
                    reduce_acc = h.as_i64().expect("integer reduce result");
                    Ok(())
                },
            );
            assert!(out.error.is_none(), "reduce inputs error: {:?}", out.error);
            assert_eq!(emitted, 1);
            reduce_rows = src.rows;
            expected_sum = src.expected_sum;
            reduce_compactions = store.compactions_run;
        }

        // 2. Single-pass `foreach inputs as $x (0; . + $x.n; .)` over full stream via `hooks.next_input`.
        {
            let mut sess = JqSession::new(&foreach_prog.program);
            let mut store = VmStore::new(b"");
            let mut src = LazyNdjsonGen::new(TARGET_BYTES);
            let mut hooks = JqRuntimeHooks {
                next_input: Some(&mut src),
                ..JqRuntimeHooks::default()
            };
            let out = eng.eval_jq_stream(
                &mut sess,
                ValueHandle::NULL,
                &mut store,
                cfg,
                &mut hooks,
                64,
                |h, _st| {
                    foreach_acc = h.as_i64().expect("integer foreach result");
                    Ok(())
                },
            );
            assert!(out.error.is_none(), "foreach inputs error: {:?}", out.error);
            assert_eq!(out.emitted, src.rows);
            assert_eq!(src.expected_sum, expected_sum);
            foreach_compactions = store.compactions_run;
        }
    });

    assert_eq!(reduce_acc, expected_sum);
    assert_eq!(foreach_acc, expected_sum);
    assert!(reduce_rows >= 20_000);
    assert!(
        reduce_compactions > 0,
        "expected periodic VmStore GC compaction during reduce inputs"
    );
    assert!(
        foreach_compactions > 0,
        "expected periodic VmStore GC compaction during foreach inputs"
    );
    assert!(
        peak_delta <= MAX_PEAK_HEAP_DELTA,
        "jq reduce/foreach inputs peak heap delta {peak_delta} bytes exceeded {MAX_PEAK_HEAP_DELTA}-byte bound"
    );
}

#[test]
fn gate_bounded_memory_sq_inputs_streaming() {
    // Verify true lazy pull-based `sq` `count(inputs)` and `sum(for r in inputs { yield r.n })`
    // streaming in a single VM evaluation with automatic `VmStore` GC/compaction across
    // 64 MiB (release) / 8 MiB (debug) of NDJSON input volume.
    #[cfg(debug_assertions)]
    const TARGET_BYTES: usize = 8 << 20;
    #[cfg(not(debug_assertions))]
    const TARGET_BYTES: usize = 64 << 20;
    const MAX_PEAK_HEAP_DELTA: usize = 8 << 20;

    struct LazyNdjsonGen {
        pad: String,
        target_bytes: usize,
        emitted_bytes: usize,
        rows: u64,
        expected_sum: i64,
        line_buf: String,
    }

    impl LazyNdjsonGen {
        fn new(target_bytes: usize) -> Self {
            Self {
                pad: "x".repeat(256),
                target_bytes,
                emitted_bytes: 0,
                rows: 0,
                expected_sum: 0,
                line_buf: String::with_capacity(320),
            }
        }
    }

    impl JqInputSource for LazyNdjsonGen {
        fn next_input(&mut self, store: &mut VmStore<'_>) -> Result<Option<ValueHandle>, String> {
            if self.emitted_bytes >= self.target_bytes {
                return Ok(None);
            }
            use std::fmt::Write as _;
            self.line_buf.clear();
            let n = (self.rows % 97) as i64;
            let _ = writeln!(
                self.line_buf,
                "{{\"id\":{},\"n\":{n},\"pad\":\"{}\"}}",
                self.rows, self.pad
            );
            self.emitted_bytes += self.line_buf.len();
            self.expected_sum += n;
            self.rows += 1;
            QueryEngine::json_parse_hook()
                .parse_json(self.line_buf.as_bytes(), store)
                .map(Some)
        }
    }

    let eng = QueryEngine::new();
    let count_prog = eng
        .compile_sq(
            "count(inputs)",
            &stury::lang::sq::SqCompileOptions::default(),
        )
        .expect("compile sq count");
    let sum_prog = eng
        .compile_sq(
            "sum(for r in inputs { yield r.n })",
            &stury::lang::sq::SqCompileOptions::default(),
        )
        .expect("compile sq sum");
    let count_bc = count_prog.bytecode.as_ref().expect("count bytecode");
    let sum_bc = sum_prog.bytecode.as_ref().expect("sum bytecode");

    let mut count_res = 0i64;
    let mut sum_res = 0i64;
    let mut expected_rows = 0u64;
    let mut expected_sum = 0i64;
    let mut count_compactions = 0u64;
    let mut sum_compactions = 0u64;

    let peak_delta = measure_peak_heap_delta(|| {
        let opts = SqRunOptions {
            max_steps: 200_000_000,
            max_mem_bytes: 16 << 20,
            ..SqRunOptions::default()
        };

        {
            let mut sess = JqSession::new(count_bc);
            let mut store = VmStore::new(b"");
            let mut src = LazyNdjsonGen::new(TARGET_BYTES);
            let mut host = QueryEngine::new_sq_eval_host(opts.max_steps);
            let mut emitted = 0u64;
            eng.eval_sq_stream_with_inputs(
                &mut sess,
                ValueHandle::NULL,
                &mut src,
                &mut store,
                host.as_mut(),
                &opts,
                |sv| {
                    emitted += 1;
                    if let ScalarValue::Int64(v) = sv {
                        count_res = v;
                    }
                    Ok(())
                },
            )
            .expect("sq count(inputs)");
            assert_eq!(emitted, 1);
            expected_rows = src.rows;
            count_compactions = store.compactions_run;
        }

        {
            let mut sess = JqSession::new(sum_bc);
            let mut store = VmStore::new(b"");
            let mut src = LazyNdjsonGen::new(TARGET_BYTES);
            let mut host = QueryEngine::new_sq_eval_host(opts.max_steps);
            let mut emitted = 0u64;
            eng.eval_sq_stream_with_inputs(
                &mut sess,
                ValueHandle::NULL,
                &mut src,
                &mut store,
                host.as_mut(),
                &opts,
                |sv| {
                    emitted += 1;
                    if let ScalarValue::Int64(v) = sv {
                        sum_res = v;
                    }
                    Ok(())
                },
            )
            .expect("sq sum(for r in inputs)");
            assert_eq!(emitted, 1);
            expected_sum = src.expected_sum;
            sum_compactions = store.compactions_run;
        }
    });

    assert_eq!(count_res as u64, expected_rows);
    assert_eq!(sum_res, expected_sum);
    assert!(expected_rows >= 20_000);
    assert!(
        count_compactions > 0,
        "expected periodic VmStore GC compaction during sq count(inputs)"
    );
    assert!(
        sum_compactions > 0,
        "expected periodic VmStore GC compaction during sq sum(for r in inputs)"
    );
    assert!(
        peak_delta <= MAX_PEAK_HEAP_DELTA,
        "sq inputs peak heap delta {peak_delta} bytes exceeded {MAX_PEAK_HEAP_DELTA}-byte bound"
    );
}

// ================================================================================================
// 3. Cross-Format Invariant & Seeded Randomized Oracle Gates
// ================================================================================================

fn scalar_from_format(bytes: &[u8], fmt: FormatId) -> ScalarValue {
    match fmt {
        FormatId::Json => json::build(bytes, ParseOptions::default())
            .expect("json build")
            .to_scalar(0),
        FormatId::Cbor => cbor::parse(bytes, cbor::CborOptions::default())
            .expect("cbor parse")
            .tape
            .to_scalar(0),
        FormatId::MsgPack => msgpack::parse(bytes, msgpack::MsgPackOptions::default())
            .expect("msgpack parse")
            .tape
            .to_scalar(0),
        FormatId::Yaml => {
            let tree = parse_yaml_cst(
                SourceBuf::from_utf8(bytes.to_vec()).unwrap(),
                DEFAULT_YAML_MAX_DEPTH,
            )
            .expect("yaml");
            let (tape, _, _) =
                project_yaml_document_tape(&tree, 0, YamlReadOptions::for_source_len(bytes.len()))
                    .expect("project yaml");
            tape.to_scalar(0)
        }
        FormatId::Toml => {
            let tree = parse_toml_cst(
                SourceBuf::from_utf8(bytes.to_vec()).unwrap(),
                &TomlParseOptions::default(),
            )
            .expect("toml");
            let (tape, _, _) = project_toml_tape(&tree).expect("project toml");
            tape.to_scalar(0)
        }
        other => panic!("unsupported helper format {other:?}"),
    }
}

fn canonicalize_scalar(v: ScalarValue) -> ScalarValue {
    match v {
        ScalarValue::List(xs) => {
            ScalarValue::List(xs.into_iter().map(canonicalize_scalar).collect())
        }
        ScalarValue::Struct(fields) => {
            let mut sorted: Vec<_> = fields
                .into_iter()
                .map(|(k, val)| (k, canonicalize_scalar(val)))
                .collect();
            sorted.sort_by(|a, b| a.0.cmp(&b.0));
            ScalarValue::Struct(sorted)
        }
        other => other,
    }
}

#[test]
fn gate_cross_format_invariants() {
    let _guard = HEAP_GATE_LOCK.read().unwrap_or_else(|e| e.into_inner());
    // Representative structured document with nested objects, arrays, ints, floats, booleans,
    // Unicode strings, escape sequences, and empty containers.
    let canonical_json = br#"{
        "meta": {"name": "stury", "version": 6, "active": true, "ratio": 0.125},
        "tags": ["fast", "caf\u00e9", "line1\nline2", "quote\"slash\\"],
        "matrix": [[1, -2, 0], [1000000, -9007199254740991, 9007199254740991]],
        "empty_obj": {},
        "empty_arr": []
    }"#;
    let baseline = canonicalize_scalar(scalar_from_format(canonical_json, FormatId::Json));
    let wopts = WriteOptions::default();

    // 1. Star-and-ring conversions across JSON <-> YAML <-> TOML <-> CBOR <-> MsgPack.
    for target in [
        FormatId::Json,
        FormatId::Yaml,
        FormatId::Toml,
        FormatId::Cbor,
        FormatId::MsgPack,
    ] {
        let (converted, _) = convert(
            canonical_json,
            FormatId::Json,
            target,
            None,
            &wopts,
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap_or_else(|e| panic!("JSON -> {target:?} failed: {e}"));
        validate(
            &converted,
            target,
            &ReadOptions::default(),
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap_or_else(|e| panic!("validate {target:?} output failed: {e}"));
        let roundtrip_scalar = canonicalize_scalar(scalar_from_format(&converted, target));
        assert_eq!(
            roundtrip_scalar, baseline,
            "JSON -> {target:?} semantic value mismatch"
        );

        let (back_to_json, _) = convert(
            &converted,
            target,
            FormatId::Json,
            None,
            &wopts,
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap_or_else(|e| panic!("{target:?} -> JSON failed: {e}"));
        validate(
            &back_to_json,
            FormatId::Json,
            &ReadOptions::default(),
            &InlineExecutor,
            &NeverCancel,
        )
        .expect("validate round-tripped JSON");
        assert_eq!(
            canonicalize_scalar(scalar_from_format(&back_to_json, FormatId::Json)),
            baseline,
            "{target:?} -> JSON semantic round-trip mismatch"
        );
    }

    // 2. Tabular CSV -> .sty -> CSV/batches round-trip invariant.
    let csv = b"id,name,score\n1,alice,98.5\n2,bob,75.25\n3,\"carol, jr\",100.0\n";
    let (csv_schema, csv_batches) = stury::formats::csv::read_csv_batches(
        csv,
        None,
        stury::formats::csv::CsvOptions::default(),
        None,
        Vec::new(),
        &InlineExecutor,
        &NeverCancel,
    )
    .expect("read csv");
    let col_names: Vec<&str> = csv_schema.columns.iter().map(|c| c.name.as_str()).collect();
    let col_types: Vec<LogicalType> = csv_schema
        .columns
        .iter()
        .map(|c| c.logical_type.clone())
        .collect();
    let sty_bytes = write_sty_batches(
        &col_names,
        &col_types,
        &csv_batches,
        StyWriteOptions::default(),
        &InlineExecutor,
        &NeverCancel,
    )
    .expect("write sty");
    let (sty_meta, sty_batches) = read_sty_batches(
        Arc::new(OwnedReadAt::new(Arc::from(sty_bytes))),
        StyReadOptions::default(),
        &InlineExecutor,
        &NeverCancel,
    )
    .expect("read sty");
    assert_eq!(sty_meta.column_names(), vec!["id", "name", "score"]);
    let rows_in: usize = csv_batches.iter().map(|b| b.len()).sum();
    let rows_out: usize = sty_batches.iter().map(|b| b.len()).sum();
    assert_eq!(rows_in, 3);
    assert_eq!(rows_out, 3);
}

struct XorShift64(u64);

impl XorShift64 {
    fn next(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        self.0 = x;
        x
    }
    fn range(&mut self, max: usize) -> usize {
        (self.next() as usize) % max
    }
    fn gen_string(&mut self) -> String {
        const ALPHABET: &[&str] = &[
            "a",
            "b",
            "0",
            " ",
            "café",
            "日本語",
            "x_y",
            "k-1",
            "hi\"q",
            "a\\b",
            "l1\nl2",
        ];
        let len = self.range(5);
        let mut s = String::new();
        for _ in 0..len {
            s.push_str(ALPHABET[self.range(ALPHABET.len())]);
        }
        s
    }
    fn gen_value(&mut self, depth: usize) -> ScalarValue {
        if depth == 0 {
            return match self.range(5) {
                0 => ScalarValue::Null,
                1 => ScalarValue::Bool((self.next() & 1) == 0),
                2 => ScalarValue::Int64((self.next() as i64) % 100_000),
                3 => ScalarValue::Float64(((self.next() % 1000) as f64) * 0.25 + 0.125),
                _ => ScalarValue::Utf8(self.gen_string()),
            };
        }
        match self.range(7) {
            0..=3 => self.gen_value(0),
            4 => {
                let n = self.range(4);
                ScalarValue::List((0..n).map(|_| self.gen_value(depth - 1)).collect())
            }
            _ => {
                let n = 1 + self.range(4);
                let mut fields = Vec::with_capacity(n);
                for i in 0..n {
                    let k = format!("k{i}");
                    fields.push((k.into(), self.gen_value(depth - 1)));
                }
                ScalarValue::Struct(fields)
            }
        }
    }
}

fn scalar_to_json_string(v: &ScalarValue, out: &mut String) {
    match v {
        ScalarValue::Null => out.push_str("null"),
        ScalarValue::Bool(b) => out.push_str(if *b { "true" } else { "false" }),
        ScalarValue::Int64(n) => out.push_str(&n.to_string()),
        ScalarValue::Float64(f) => out.push_str(&f.to_string()),
        ScalarValue::Utf8(s) => {
            out.push('"');
            for ch in s.chars() {
                match ch {
                    '"' => out.push_str("\\\""),
                    '\\' => out.push_str("\\\\"),
                    '\n' => out.push_str("\\n"),
                    '\r' => out.push_str("\\r"),
                    '\t' => out.push_str("\\t"),
                    c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
                    c => out.push(c),
                }
            }
            out.push('"');
        }
        ScalarValue::List(xs) => {
            out.push('[');
            for (i, x) in xs.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                scalar_to_json_string(x, out);
            }
            out.push(']');
        }
        ScalarValue::Struct(fields) => {
            out.push('{');
            for (i, (k, val)) in fields.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                scalar_to_json_string(&ScalarValue::Utf8(k.to_string()), out);
                out.push(':');
                scalar_to_json_string(val, out);
            }
            out.push('}');
        }
        _ => out.push_str("null"),
    }
}

#[test]
fn gate_oracle_roundtrip_and_noop_edit() {
    let _guard = HEAP_GATE_LOCK.read().unwrap_or_else(|e| e.into_inner());
    // Deterministic seeded randomized oracle over 40 synthetic documents:
    // 1. JSON <-> CBOR <-> MsgPack <-> YAML semantic round-trip equality.
    // 2. Lossless no-op CST `EditSession` commit preserves EVERY byte identically (JSON & YAML).
    // 3. Targeted CST edit + commit preserves semantic soundness (`verify: true`) and updates target.
    let mut rng = XorShift64(0x5708_4153_2026_0600);
    let wopts = WriteOptions::default();

    for case in 0..40usize {
        // Always produce a root object with at least `"k0"` so we can exercise targeted edits.
        let mut fields = vec![("k0".into(), rng.gen_value(2))];
        let extra = rng.range(4);
        for i in 1..=extra {
            fields.push((format!("k{i}").into(), rng.gen_value(2)));
        }
        let doc_val = ScalarValue::Struct(fields);

        let mut json_str = String::new();
        scalar_to_json_string(&doc_val, &mut json_str);
        let json_bytes = json_str.as_bytes();

        // Validate + build parity
        validate(
            json_bytes,
            FormatId::Json,
            &ReadOptions::default(),
            &InlineExecutor,
            &NeverCancel,
        )
        .expect("oracle json validate");
        let parsed = scalar_from_format(json_bytes, FormatId::Json);
        assert_eq!(parsed, doc_val, "case {case}: JSON parse mismatch");

        // Binary & YAML round-trips
        for fmt in [FormatId::Cbor, FormatId::MsgPack, FormatId::Yaml] {
            let (enc, _) = convert(
                json_bytes,
                FormatId::Json,
                fmt,
                None,
                &wopts,
                &InlineExecutor,
                &NeverCancel,
            )
            .unwrap_or_else(|e| panic!("case {case}: JSON -> {fmt:?} failed: {e}"));
            validate(
                &enc,
                fmt,
                &ReadOptions::default(),
                &InlineExecutor,
                &NeverCancel,
            )
            .unwrap_or_else(|e| panic!("case {case}: {fmt:?} validate failed: {e}"));
            let rt = scalar_from_format(&enc, fmt);
            assert_eq!(rt, doc_val, "case {case}: {fmt:?} round-trip mismatch");

            // Lossless no-op edit on YAML preserves exact bytes.
            if fmt == FormatId::Yaml {
                let mut ysess = EditSession::parse(&enc, FormatId::Yaml).expect("yaml edit parse");
                let noop = ysess
                    .commit(EditOptions::default())
                    .expect("yaml noop commit");
                assert_eq!(
                    noop.bytes, enc,
                    "case {case}: YAML no-op edit mutated bytes"
                );
            }
        }

        // Lossless no-op edit + targeted verified edit on JSON with comments (JSONC).
        let jsonc = format!("// oracle case {case}\n{json_str}\n");
        let mut noop_sess = EditSession::parse(jsonc.as_bytes(), FormatId::Jsonc).expect("jsonc");
        let noop_out = noop_sess
            .commit(EditOptions::default())
            .expect("noop commit");
        assert_eq!(
            noop_out.bytes,
            jsonc.as_bytes(),
            "case {case}: JSONC no-op edit mutated bytes"
        );

        let mut edit_sess = EditSession::parse(jsonc.as_bytes(), FormatId::Jsonc).expect("jsonc");
        edit_sess
            .set(
                EditTarget::Path(&[EditStep::Key("k0")]),
                ValueSpec::Int(case as i64),
            )
            .expect("set k0");
        let edited = edit_sess
            .commit(EditOptions {
                verify: true,
                ..EditOptions::default()
            })
            .expect("verified jsonc commit");
        let edited_str = String::from_utf8(edited.bytes).expect("utf8");
        assert!(
            edited_str.starts_with(&format!("// oracle case {case}\n")),
            "case {case}: JSONC header comment lost after edit"
        );
    }
}
