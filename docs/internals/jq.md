# jq Language Engine (`jq`)

`jq` implements the jq query language over `lib/query` values and `tape` documents. It depends only on `lib/*` (no format packages), holds no mutable globals or thread-local state, compiles programs into immutable ASTs that concurrent runs can share, and evaluates with an explicit frame stack so deeply nested filters and inputs cannot exhaust the native call stack.

## Frontend and Compilation

`lex.odin` tokenizes jq syntax, string interpolations, format escapes, and fact/attribute steps (`.@fact`, `.&attr`, `.@(expr)`, `.&[expr]`). `parse.odin`, `grammar_tables.odin`, and `actions.odin` run a table-driven LALR parser that builds an AST (`ast.odin`) into a per-program arena (`Unit`).

`compile.odin` parses the user program, links `import` and `include` modules (`modules.odin`, `module_builtins.odin`), parses the built-in jq prelude (`builtins.odin`), and iteratively resolves every variable, label, global (`$ENV`, `$__prog_args`, caller variables), function definition, and builtin reference into lexical hop and slot coordinates (`Ref`). Value parameters (`def f($x): ...`) desugar into explicit `.Bind` nodes.

Two post-resolution passes run before freezing the program:

- **Prelude inlining (`inline.odin`):** Inlines small, non-binding, non-recursive prelude functions at call sites and reorders `Unit.order` bottom-up.
- **Static marking (`compile_mark.odin`):** A fixed-point pass marks single-output nodes (`.Single`), distinct-key object literals (`.Distinct_Keys`), `where/0` usage (`Program.uses_where`), and height-bounded `.Native` subtrees (including `[t[] | f]` maps and single-variable `reduce` loops over `t[]` or `range(...)`).

## Evaluator

`run.odin` exposes `Run`, `Hooks`, `Run_Options`, `run_value`, and `run_count`. Each `Run` owns a `Machine` (`machine.odin`, `machine_eval.odin`, `machine_emit.odin`, `machine_ret.odin`) holding the heap pointer, globals, hooks, step and cancel counters, compiled regex/CSS caches, and a chunked frame stack (`env.odin`).

Execution uses a push-based continuation loop (`drive`) switching over three modes:

- **`.Eval` (`machine_eval.odin`):** Steps a node (`step_eval`, `eval_once`) while checking taint, step budgets, and cooperative cancellation chunks (`CANCEL_CHECK_CHUNK`). Tail transitions loop in place without returning to `drive`.
- **`.Emit` (`machine_emit.odin`):** Delivers an output value (and optional tracked path) to continuation frame `r.k` (`step_emit`), or to the caller's `Output` sink when `r.k == nil`.
- **`.Ret` (`machine_ret.odin`):** Unwinds or resumes the top stack frame (`step_ret`) on `.Go`, `.Break`, `.Fail`, `.Halt`, or uncatchable `.Taint`.

Lexical environments (`Env` in `env.odin`) are reference-counted heap blocks of value or closure slots. `env_free` reclaims chains iteratively with an inline stack buffer before spilling so closure release stays safe under OOM. Control-flow frames live in `flow.odin` (steps, iteration, `range`, `try`, binary ops, `limit`), `fold.odin` and `destruct.odin` (`as` bindings, pattern destructuring, `reduce`, `foreach`), `calls.odin` (function calls, filter closures, generator builtins), `update.odin` (`path`, `=`, `|=`, `op=`, `//=`), and `css.odin` (`css(selector)` over markup documents).

## Native Fast Paths

Subtrees marked `.Native` produce at most one value, call no user functions, and have bounded AST height (`NATIVE_HEIGHT`), so they run directly on the native stack without pushing machine frames:

- **`native.odin` and `native_parts.odin`:** Evaluates expressions directly, walking chained `.a.b.c.d` field lookups iteratively over `.Node` documents via `tape.member` without intermediate `Doc_Block` refcount churn, and short-circuiting integer arithmetic and plain-string `==`/`!=` comparisons inline.
- **`native_fast.odin`:** Executes simple non-optional updates (`native_update`), `[t[] | f]` array maps (`native_map`), and flat key extraction for `sort_by`, `group_by`, `unique_by`, `min_by`, and `max_by` (`eval_by_keys`), walking non-partial `.Node` arrays directly via `tape.node_after`.
- **`native_loops.odin`:** Fuses streaming `t[] | f` pipelines into one loop (`native_stream_map`) when `r.k` is top-level output, `.Collect`, or `.Tally`, and runs eligible `reduce` expressions over `t[]` or `range(...)` in place (`native_reduce`) reusing a single `Env` slot.
- **`machine_emit.odin`:** Inlines `.Native` pipe stages directly inside `step_emit` without `env_retain` or `.Eval` round-trips.

## Builtins, Standard Library, Joins, and Errors

- **Core builtins:** Values and `bsearch` (`values.odin`), path steps (`steps.odin`, `static_paths.odin`), arithmetic and comparison (`ops.odin`), math dispatch (`math.odin`), text/encoding/formatting (`text_builtins.odin`, `format.odin`, `render.odin`), regex (`regex.odin`), time dispatch (`time.odin`), and `css/1` (`css.odin`).
- **Standard library (`stdlib_*.odin`):** Libm math and Bessel functions (`stdlib_math.odin`, `stdlib_math_bessel.odin`), statistics (`stdlib_statistics.odin`), hashes and HMACs (`stdlib_digest.odin`), number formatting (`stdlib_number_format.odin`), RFC 3339 and strftime/strptime time handling (`stdlib_time.odin`, `stdlib_time_format.odin`, `stdlib_time_parse.odin`, `stdlib_time_rfc3339.odin`), text parsers for URL forms/logfmt/pointers (`stdlib_read_text.odin`), address/IP helpers (`stdlib_address.odin`), and tabular row helpers (`stdlib_rows.odin`).
- **Joins (`join.odin`):** Provides `JOIN_STDLIB` (`compile_with_joins`) and native `query.Hash_Index` / lookup-object builders (`join_index_build`, `join_lookup_object`, `join_hash_eval`) that reuse one `Run` across rows and bypass the machine loop via `eval_native` for native key filters.
- **Errors (`errors.odin`):** Formats `query.Error` values and compile diagnostics into jq-compatible messages, separating catchable runtime errors from uncatchable memory, budget, cancellation, and partial-document taint failures.

## Query Planning

Static analysis (`plan.odin`, `plan_demand.odin`, `plan_hints.odin`, `plan_scan.odin`, `embed.odin`, `embed_plan.odin`, `embed_provider.odin`) produces a `Plan` (embedding `query.Plan`) for a compiled `Program` without running it:

- **Need algebra (`plan.odin`):** Models required input paths, grains (`.Exists`, `.Keys`, `.Whole`), element limits, and fact sensitivity, plus auxiliary external variable demands (`analyze_with_vars`).
- **Backward demand transfer (`plan_demand.odin`):** Propagates output demands backward through pipes, indexing, slicing, bindings, folds, builtins, and non-recursive function calls, with memoization and depth/path caps.
- **Serial flags and hints (`plan_hints.odin`, `plan_scan.odin`):** Scans reachable AST nodes for serialization requirements (`Inputs`, `Position`, `Messages`, `Halts`, `Recurses`) and extracts execution hints (`Per_Element_Split`, `Projection_Template`, `Conditional_Whole`) for `engine`.
