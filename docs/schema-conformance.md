# Schema engine and conformance

`stury::ops::schema` validates data against JSON Schema, W3C XSD 1.0, XML DTD, SQL DDL, and `.sty` metadata, and also supports schema inference, breaking-change analysis, migration planning, and code generation. The module is `no_std + alloc` and enforces `#![forbid(unsafe_code)]`.

For CLI examples and workflows, see [Schemas: validation, inference, breaking changes, and codegen](guides/schemas-and-evolution.md). This page covers dialect support, conformance test results, and how the engine works internally.

## Supported schema dialects (`SchemaDialect`)

All supported schema dialects compile into one read-only arena representation (`SchemaDoc`) with cross-dialect regex normalization:

| Dialect | Rust loader | Notes |
| --- | --- | --- |
| **JSON Schema Draft-04** (`http://json-schema.org/draft-04/schema#`) | `load_json_schema` | Auto-detected from `$schema` or explicit override |
| **JSON Schema Draft-06** (`http://json-schema.org/draft-06/schema#`) | `load_json_schema` | Auto-detected (`$id`, `const`, `contains`, `propertyNames`, boolean schemas) |
| **JSON Schema Draft-07** (`http://json-schema.org/draft-07/schema#`) | `load_json_schema` | Adds `if`/`then`/`else`, `dependencies`, `const` |
| **JSON Schema Draft 2019-09** (`https://json-schema.org/draft/2019-09/schema`) | `load_json_schema` | Adds `$defs`, `$recursiveRef`/`$recursiveAnchor`, `unevaluatedProperties`/`unevaluatedItems`, `dependentRequired`/`dependentSchemas` |
| **JSON Schema Draft 2020-12** (`https://json-schema.org/draft/2020-12/schema`) | `load_json_schema` | Default dialect; `$dynamicRef`/`$dynamicAnchor`, `prefixItems`, `minContains`/`maxContains`, `unevaluated*` |
| **W3C XML Schema (XSD) 1.0** (`fmt-xml`) | `load_xsd_schema` | Counting Glushkov automata, compile-time UPA checking, namespaces, `xsi:nil`, `xs:include`/`xs:import`/`xs:redefine` |
| **XML DTD** (`fmt-xml`) | `load_dtd_schema` / `parse_dtd` / `validate_xml_internal_dtd` | Standalone `.dtd` files and internal `<!DOCTYPE [...]>` subsets (`ELEMENT`, `ATTLIST`, `ENTITY`, `NOTATION`, CLI `--dtd`) |
| **SQL DDL** | `load_ddl_schema` / `parse_ddl_tables` | `CREATE TABLE` with folded `ALTER TABLE`, `NOT NULL`, `NUMERIC(p,s)`, and `CHECK(...)` |
| **Native `.sty` metadata** (`fmt-sty`) | `from_sty_meta` / `from_logical_columns` | Direct lowering from `StyFileMeta` or `LogicalType` columns |

### Official `JSON-Schema-Test-Suite` pass matrix

Measured in CI (`tests/it/schema_conformance.rs`) against the vendored `tests/fixtures/JSON-Schema-Test-Suite/` and `tests/fixtures/schema-meta/` suites: 0 schema compile errors and **100.0% required pass rate** across all 5 drafts.

| Draft | Required | Optional | Format (`optional/format`) |
| --- | ---: | ---: | ---: |
| **Draft-04** | **616 / 616 (100.0%)** | 95 / 102 | 288 / 294 |
| **Draft-06** | **839 / 839 (100.0%)** | 101 / 108 | 392 / 417 |
| **Draft-07** | **927 / 927 (100.0%)** | 109 / 120 | 721 / 830 |
| **Draft 2019-09** | **1,259 / 1,259 (100.0%)** | 139 / 160 | 798 / 910 |
| **Draft 2020-12** | **1,300 / 1,300 (100.0%)** | 143 / 164 | 798 / 910 |
| **Total (5 Drafts)** | **4,941 / 4,941 (100.0%)** | **587 / 654** | **2,997 / 3,361** |

### External reference resolution and load limits

Schema loading is offline by default: `EmptyResolver` rejects external URIs so untrusted schemas cannot trigger network requests or arbitrary file reads. Library callers pass a `MapResolver` or custom `SchemaResolver` to map `$ref`, `xs:include`, `xs:import`, and `xs:redefine` locally. Circular includes fail with `SchemaError::CyclicInclude`.

Default limits in `SchemaLoadOptions`:

- `max_depth`: `128`
- `max_nodes`: `131_072`

## How the 3-tier validator works

When compiling a schema, Tarjan strongly connected component analysis tags each `SchemaNode` with the lightest execution tier (`ExecTier`) it needs:

1. **Tier 1 (streaming JSON, no DOM):** Simple structural schemas validate raw RFC 8259 JSON bytes directly during parsing via `DemandSink`. Unneeded subtrees are skipped, `fail_fast` stops on the first violation, per-depth frame state is O(1), and regexes step byte-by-byte (`WhiteSpaceMode` aware). Only subtrees that hit Tier 2 or Tier 3 nodes are spooled.
2. **Tier 2 (`TreeTape`, XSD 1.0, and columnar batches):** Handles backtracking combinators (`anyOf`, `oneOf`, `not`, `if`/`then`/`else`), exact `Decimal128` numeric bounds and `multipleOf`, Unicode scalar string lengths, and RFC `format` checks (`email`, `uri`, `uuid`, `date`, `date-time`, `ipv4`, `ipv6`, etc.). Also runs XSD 1.0 `CountingAutomaton` content models (`validate_xml_bytes`) and validates Arrow-compatible batches directly (`validate_batch`, `validate_batch_named`) without converting rows to JSON.
3. **Tier 3 (dynamic scope and annotations):** Handles Draft 2019-09 and 2020-12 `$dynamicRef`/`$recursiveRef` resolution plus `unevaluatedProperties` and `unevaluatedItems` annotation tracking (including schema-false discard and cousin isolation).

### Validation controls (`ValidateOptions` and `ValidateScratch`)

- `max_errors`: `64` (default)
- `fail_fast`: `false` (`ValidateOptions::fail_fast()` sets `fail_fast = true, max_errors = 1`)
- `assert_format`: `Option<bool>` (overrides the dialect default for JSON Schema `format` keywords)
- `max_steps`: `10_000_000` (sets `report.truncated = true` if reached)
- `max_depth`: `256` (instance nesting ceiling)
- `ValidateScratch`: caller-owned reusable regex cache and unescape buffer, keeping library state free of globals

## XSD 1.0 content models and UPA

`parse_xsd_schema` compiles XSD 1.0 complex-type content models (`xs:sequence`, `xs:choice`, `xs:all`, bounded and unbounded `minOccurs`/`maxOccurs`, and `xs:any` wildcards with `processContents`) into `CountingAutomaton` Glushkov automata. Ambiguous models are rejected at compile time under W3C XSD 1.0 Unique Particle Attribution (UPA) with `SchemaError::UpaViolation`. XSD 1.1 features such as `xs:assert` or `xs:alternative` return `SchemaError::UnsupportedDialectFeature`.

## Refutational schema subsumption (`is_subschema`)

Available under feature `schema-tools` (`schema`), `is_subschema(s1, s2, opts)` checks whether every document valid under `s1` is also valid under `s2` (`L(s1) ⊆ L(s2)`). It returns a three-valued `SubsumptionVerdict`:

- **`Yes`:** Proven that `s1` is a subschema of `s2`.
- **`No(Counterexample)`:** Proven non-subsumption with a concrete `witness_json`, `failing_path` (RFC 6901 JSON Pointer or XML path), and `violated_rule`. Every `No` result must pass a dual-sided validation check (the witness passes `s1` and fails `s2`), preventing false-positive breaking reports.
- **`Unknown(UnknownReason)`:** The schemas exceed the decidable budget (`BranchLimitExceeded`, `NonRegularRegex`, `OpaqueSqlCheck`, `FuelExhausted`, `DepthExceeded`, `UnsupportedConstraint`, `DfaProductLimitExceeded`, `MultipleOfPeriodLimitExceeded`, `WitnessVerificationInconclusive`).

`is_subschema` checks containment using:

- Bounded DNF expansion (`max_dnf_branches = 32`) and Kleene 3-valued union refutation.
- Co-inductive `$ref` cycle assumptions (`max_depth = 64`, `max_fuel = 50_000`, `max_memo = 32_768`).
- Exact `Decimal128` numeric intervals (with a 10,000-step `multipleOf` LCM cap), anchored `dense::DFA` product BFS (`max_dfa_product_states = 65_536`, 512 KiB budget) for regular patterns, and `CountingAutomaton` product reachability for XSD 1.0.
- Disjoint key-partition object containment and aligned tuple/list array containment.

## Breaking-change impact and migration plans (`impact`, `migrate`)

Available under features `schema-tools` + `cst`:

- `analyze_impact(old, new, mode, opts)` and `analyze_json_schema_impact(...)` check `CompatMode::Backward` (`L(old) ⊆ L(new)`), `CompatMode::Forward` (`L(new) ⊆ L(old)`), or `CompatMode::Full`.
- Results classify both the overall schema change and each enclosing container as `CompatVerdict::Compatible`, `CompatVerdict::ReviewRequired`, or `CompatVerdict::Breaking` (with verified counterexamples).
- `plan_migration` builds a `MigrationPlan` containing online-safe `ALTER TABLE` statements (`safe_ddl`) and, for breaking or review-required changes, a 3-phase rollout (`MigrationPhase` 1: Expand, 2: Backfill & Verify, 3: Contract) with `requires_data_scan` flagged whenever existing stored data must be checked before contracting.

## Streaming schema inference (`infer`)

Available under feature `schema-tools`:

- Entry points: `infer_json`, `infer_json_two_pass`, `infer_ndjson_two_pass`, `infer_tape`, `infer_batches`, and incremental `SchemaInferrer`.
- Tracks an associative, commutative `PathStats` summary over JSON/NDJSON (`DemandSink`), `TreeTape`, or `VectorBatch` using `UltraLogLog`, `FlatKll`, and `DdSketch` sketches.
- Bounds memory via `InferOptions` (`DEFAULT_MAX_ACTIVE_PATHS = 4_096`, `DEFAULT_MAX_BYTES = 19_840_000`, deterministic `DEFAULT_INFER_SEED`). High-cardinality object keys collapse into map schemas, and Good-Turing unseen-mass estimation (`enum_good_turing_max`) keeps inferred `enum` lists from overfitting small samples.
- Two-pass entry points (`infer_json_two_pass`, `infer_ndjson_two_pass`) re-validate the input on a second pass to verify coverage and widen overly tight bounds.

## Multi-target code generation (`codegen`)

Available under feature `schema-tools`:

`codegen_lower(&schema_doc, &opts)` lowers a `SchemaDoc` to `CodegenIr` (type hoisting, structural deduplication, discriminated unions, and Tarjan SCC cycle boxing). `codegen_emit(&schema_doc, target, &opts)` generates output for 5 targets (`CodegenTarget`):

1. **`CodegenTarget::Rust`:** Structs, tagged/untagged enums, and type aliases, with optional `rust_no_std` and `rust_serde` derives/rename attributes.
2. **`CodegenTarget::TypeScript`:** Interfaces, discriminated/literal unions, tuples, and `Record` maps.
3. **`CodegenTarget::Python`:** Python 3.10+ `@dataclass` (`PythonStyle::Dataclass`) or `TypedDict` (`PythonStyle::TypedDict`) definitions with `from __future__ import annotations`.
4. **`CodegenTarget::SqlDdl`:** Standard SQL `CREATE TABLE` statements with `NOT NULL`, `NUMERIC(p,s)`, and `CHECK(...)` constraints.
5. **`CodegenTarget::JsonSchema202012`:** Canonical sorted-key JSON Schema Draft 2020-12.

## Running conformance tests

```sh
cargo test --test it schema_conformance
```

## See also

- [Schemas: validation, inference, breaking changes, and codegen (CLI guide)](guides/schemas-and-evolution.md)
- [Rust library guide](guide.md)
- [CLI reference](cli.md)
