# JSONPath (`jsonpath`)

`jsonpath` implements RFC 9535 JSONPath over `lib/query`. It imports no format package and evaluates uniformly over any `tape.Document` wrapped in `query.Value` as well as built `query.Value` trees. Both compilation and evaluation use explicit stacks with no native recursion, enforce depth, step, and memory budgets plus external cancellation, and abort uncatchably on partial-document taint.

## Compilation and Typing

`compile` parses a query string into an immutable `Program` backed by a `mem.Dynamic_Arena` (plus a `const_heap` initialized lazily for frozen big-integer literals) and frees everything in `destroy_program`. A compiled `Program` is read-only and safe to share across concurrent `Run` instances.

- **`ast.odin`:** `Program`, `Query`, `Segment`, `Selector`, `Expr`, and `Compile_Error`.
- **`lex.odin`:** RFC 9535 §2.1 blank-space skipping (`SP`, `HTAB`, `LF`, `CR`), strict UTF-8 decoding, string literal unescaping (enforcing quote-specific `\'`/`\"` rules and surrogate pairs), safe integer parsing (`[-(2^53)+1, (2^53)-1]`, rejecting `-0` and leading zeros), filter number literals, and index/slice selectors.
- **`parse.odin` and `parse_expr.odin`:** Explicit-stack state machine (`Parser` plus `Parse_Frame` stack bounded by `Compile_Options.max_depth`) that parses queries, bracketed selections, filter expressions, and function calls while enforcing RFC 9535 §2.4 well-typedness (`ValueType`, `LogicalType`, `NodesType`), `singular-query` rules (rejecting inner bracket whitespace), and standard function arities and parameter types (`length`, `count`, `match`, `search`, `value`). Literal pattern arguments to `match` and `search` compile ahead of time via `lib/base/regex` in `.I_Regexp_Anchored` or `.I_Regexp` mode; invalid I-Regexps are marked `.Invalid` and evaluate to `LogicalFalse`.

## Query Planning (`plan.odin`, `hints.odin`, `embed.odin`)

`plan.odin` analyzes `prog.root` into `prog.plan` (`query.Plan`) using explicit worklists (`Seg_Work`, `Expr_Work`) over a temporary arena:

- **Main demand (`plan.main`):** Collects `query.Demand_Path` entries with minimal grains: `.Whole` for output leaves and non-ordered container equality, `.Keys` for `length()`, negative indices, and slices, and `.Exists` for existence tests and scalar comparisons. Root `$` and root descendants (`$..x`) fall back to `.Whole`; scoped descendants (`$.sub..x`) keep only the prefix `.Whole`.
- **Hint 1 (`hints.split` in `hints.odin`):** Detects `prefix[*].rest` and `prefix[?pred].rest` when neither `pred` nor `rest` references `$`, emitting a `.Stream` `Per_Element_Split` with per-element `each_demand`.
- **Hint 2 (`hints.projection` in `hints.odin`):** Detects static single-path (`$.a.b[0].c` -> `.Single`) and static multi-selector (`$.user['id', 'name']` -> `.Stream`) projections, setting `omit_absent = true` so `engine`'s direct projector omits absent leaves under JSONPath rules rather than emitting `null`.

## Evaluation and Fast Paths

`eval.odin`, `step.odin`, `fast.odin`, `fast_descend.odin`, and `expr.odin` implement evaluation through a reusable `Run` (`run_init`, `run_value`, `run_destroy`) and one-shot `eval`. Callers provide an `Emit_Proc` receiving each owned `query.Value` and borrowed RFC 9535 §2.7 normalized path (formatted lazily by `norm_path.odin` only when `Eval_Options.want_paths` is true). Returning `false` stops with `.Stopped`.

- **Direct fast paths (`fast.odin`, `fast_descend.odin`):** When `!has_steps`, `run_init` classifies `prog.root` into `Static_Chain` (all single-selector `.Name`/`.Index` child segments), `Wildcard_Chain` (`prefix[*].suffix`), `Filter_Chain` (`prefix[?simple_pred].suffix`), or `General`. Fast paths walk static chains in place without pushing VM frames, stream wildcard and filter containers over a stack `query.Cursor` (formatting normalized paths incrementally onto `Run.path_buf` when `want_paths` is set), and evaluate simple non-recursive filter expressions (`==`, `!=`, `<`, `<=`, `>`, `>=`, static `match`/`search`, `length`, `count(prefix[*])`, singular existence, and top-level `&&`/`||`/`!`) directly.
- **Explicit-stack VM (`eval.odin`, `step.odin`):** Handles general queries, `want_paths`, step budgets, and `cancel` safepoints (`CANCEL_CHECK_CHUNK = 256`). Consecutive static `.Name`/`.Index` segments collapse in place when paths are not tracked, `deliver_node` transfers ownership of `f.val` without an extra retain/release pair, `step_descend` skips pushing descendant frames for scalar leaves and matches single `.Name` selectors directly, and `drop_frame` releases only active slots for the frame kind.
- **Comparisons and I-Regexp (`expr.odin`):** Implements RFC 9535 §2.3.5.2.2 rules (`Nothing == Nothing`, `Nothing != null`, `NaN` unordered/unequal, `<` restricted to matching numbers/strings/bytes, `<=` defined as `(<) || (==)`). Dynamic regex patterns compile into a per-`Run` bounded `Dyn_Regex_Cache` (up to 64 entries) on the heap allocator, and `regex.search` receives either `0` (when unlimited, even with `cancel != nil`) or `steps_left + steps_rem` (deducting `scratch.spent` across both counters).
- **Taint and budgets:** Every document read checks `h.tainted` and `query.value_has_partial` before emitting or comparing containers. A partial-read miss aborts immediately with `.Tainted` without being caught by filters or negations. Memory, depth, step, and cancellation limits abort cleanly with `.Exceeded` and release all held values and frames on exit.
