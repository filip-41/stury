# Shapes and Declarative Checks

`sq` provides two complementary validation mechanisms that can be used separately or combined in a single `.sq` program:

1. **`shape` contracts** — structural types checked up front on `input`, external `source` files, and typed `let` bindings, producing rich native schema diagnostics.
2. **`check { ... }` blocks** — domain-specific `assert` and `warn` rules with full expression power and source-location provenance.

---

## `shape` declarations

Declare structural contracts with `shape Name { ... }`:

```sq
shape Owner {
  team: string,
  owner: string,
}

shape Service {
  name: string,
  team: string,
  replicas: int,
  note?: string?,
  ports?: [int],
  labels: { [string]: string },
  ...
}

shape Config {
  services: [Service],
  started?: datetime,
}
```

### Shape rules and types

- **Closed by default:** Extra undeclared fields are rejected unless a trailing `...` opens the shape.
- **Required by default:** `field: T` requires the key to be present. `field?: T` marks the key optional (may be omitted).
- **Non-nullable by default:** `T?` allows `null` in addition to `T`. Combine both (`note?: string?`) for an optional nullable field.
- **Supported type expressions:**

| Type | Matches |
| --- | --- |
| `bool` | `true` or `false` |
| `int` | Exact integer number (rejects fractional floats and strings) |
| `float`, `number` | Any finite JSON number |
| `string` | UTF-8 string |
| `bytes` | Binary byte string |
| `date` | Calendar date (`YYYY-MM-DD`, native or valid RFC 3339 date string) |
| `time` | Local time (`HH:MM` or `HH:MM:SS[.frac]`) |
| `datetime` | Timestamp (`YYYY-MM-DD[T ]HH:MM[:SS[.frac]][Z\|±HH:MM]`) |
| `any` | Any JSON/stury value |
| `[T]` | Array whose elements match `T` |
| `{ [string]: V }` | Map/object whose values all match `V` (map keys must be non-nullable `string`) |
| `ShapeName` | Previously declared named `shape` |
| `T?` | Nullable variant of any type above |

### Validating `input`, `source`, and `let`

Attach shapes to `input`, `source`, or `let` declarations:

```sq
input: Config;
source owners: [Owner] = 'docs/demo/files/owners.csv';

let primary: Service = input.services[0];
primary.name
```

- `input: Type;` compiles the shape into stury's native schema engine and validates the primary input document up front before the program body runs.
- `source name: Type = 'path';` validates the external source against `Type`.
- `let name: Type = expr;` checks the bound value semantically without implicit string-to-number coercion.

#### Field reads checked against closed shapes

A typed root (`input: T`, `source s: T`, `let x: T`, or a typed `def` parameter `def f(x: T)`) also gives the compiler a static type. It follows member access (`.f`, `?.f`, `x['f']`), indexing and slicing of `[T]`, `[*]`, `for` and `group` bindings (identifiers and record/array patterns), untyped `let x = <typed expr>`, `group ... into rows`, and the left side of `??`. Reading a field that a closed shape does not declare is a compile error (exit `3`):

```sq
shape Service { name: string, replicas: int }
input: { services: [Service] };

for s in input.services { yield s.nmae }
# error: shape 'Service' has no field 'nmae'; did you mean 'name'?
```

Open shapes (`...`), map types (`{ [string]: V }`, any key), `any`, and expressions of unknown type are never checked, nor are facts (`.@x`), attributes (`.&x`), or update targets (`set s.new = ...`, `insert`, `rename`, `drop`). **Without a declared shape**, a typo like `{ nmae: input.nmae }` evaluates `input.nmae` to `absent`, omits the entry, and returns `{}` with exit `0`; declare a closed `shape` on `input` (or `source`/`let`/`def`) to catch field typos statically. Optional fields (`f?: T`) count as declared. The check is compile-time only; runtime validation is unchanged.

### Rich native schema diagnostics

Because `shape` declarations lower directly to stury's schema validator, validation failures report precise native diagnostics rather than generic type errors:

- **RFC 6901 JSON Pointer field path** pointing to the exact failing member or array element (e.g. `/services/2/replicas`).
- **Expected vs actual type or constraint** (missing required property, unexpected additional property on a closed shape, wrong scalar type, invalid date/time format).
- **Source `loc`** (file, 1-based line and column, or byte offset for binary formats) resolved directly from the document tape.

---

## Declarative `check { ... }` blocks

A top-level `check { ... }` block validates cross-field invariants, business rules, ranges, patterns, and multi-source consistency, emitting structured findings instead of query values:

```sq
shape Service {
  name: string,
  team: string,
  replicas: int,
  image?: string,
  ...
}

input: { [string]: any };
source owners = 'docs/demo/files/owners.csv';

check {
  assert present(input.services) else 'missing services list'

  for s in input.services where present(s.name) {
    let r = try_int(s.replicas)
    where not (s.exempt ?? false)

    assert on s.replicas: present(r) and r >= 1
      else f"service '{s.name}' replicas must be an integer >= 1"

    warn on s: not matches(s.image ?? '', ~r/:latest$/)
      else f"service '{s.name}' uses mutable :latest image tag"

    assert on s.team: s.team in [sources.owners[*].team]
      else f"unknown team '{s.team}' for service '{s.name}'"
  }
}
```

### `check` items and semantics

- **`assert [on <view>:] <cond> [else <msg>]`**: Emits an **`error`** finding when `<cond>` is falsy (`false`, `null`, or `absent`).
- **`warn [on <view>:] <cond> [else <msg>]`**: Emits a **`warning`** finding when `<cond>` is falsy.
- **`for pat in seq [where cond] { where ...; let ...; <items> }`**: Iterates any array or sequence (arbitrarily nested). An optional header `where <cond>` right before `{` gates entry into the block and composes with body `where` and `let` clauses (which must precede `assert`/`warn`/nested `for` items).
- **Messages (`else <expr>`):** Evaluated only when the rule fails. If `else` is omitted or evaluates to `null`/`absent`, `sq` uses the fallback message (`"assertion failed"` or `"warning"`). Non-string message results raise a runtime error.
- **Provenance (`on <view>:`):**
  1. Uses the source location of `<view>` when `on <view>:` is provided (if `<view>` is `absent`, falls back to step 2).
  2. Otherwise uses the innermost enclosing `for` row binding.
  3. Otherwise uses `input`.

Each finding carries `{ severity, message, loc }`, where `loc` has `{ offset, length, line?, column?, format?, file? }` (or `null` if the target has no document origin).

---

## Running `stury check --sq`

Under `stury check --sq`, explicit `check { ... }` wrappers are optional:

- **Shape-only programs** (`shape S { ... } input: S;`) run directly without an empty `check {}`.
- **Unwrapped check statements** (`assert ...`, `warn ...`, `for ... { assert ... }`) run directly without `check { ... }`.
- **Plain boolean expressions** (`input.server.port > 0`) are automatically wrapped as `assert <expr>`.
- Explicit `check { ... }` blocks continue to work identically in both `stury check --sq` and `stury --sq`.

```sh
# Plain boolean expression shortcut
stury check --sq 'input.server.port > 0' docs/demo/files/server.toml

# Shape-only validation without empty check {}
stury check --sq 'shape Server { port: int, ... } shape Doc { server: Server } input: Doc;' \
  docs/demo/files/server.toml

# Unwrapped assert/warn/for statements (or explicit check { ... })
stury check --sq 'assert on input.server.port: input.server.port > 0 else "bad port"' \
  docs/demo/files/server.toml
stury check --sq 'for s in input.services where s.team == "core" { assert (try_int(s.replicas) ?? 0) >= 2 }' \
  docs/demo/files/services.yaml

# Load rules from a .sq file (-f); relative `source` paths resolve against the .sq file's directory
stury check --sq -f rules.sq docs/demo/files/services.yaml

# Multi-record framed streams (NDJSON, multi-doc YAML `---`, CBOR sequences) check every record with file-accurate line/col/offset
stury check --sq 'assert on input.name: input.name != ""' users.ndjson
stury check --sq 'assert on input.replicas: input.replicas >= 1' deploy-multi.yaml

# Unified CI reports: json, sarif, github, gitlab, junit
stury check --sq -f rules.sq --report json docs/demo/files/services.yaml
stury check --sq -f rules.sq --report sarif docs/demo/files/services.yaml

# Incremental adoption with baselines (line-independent SHA-256 fingerprints)
stury check --sq -f rules.sq --update-baseline .stury-baseline.json config/*.yaml
stury check --sq -f rules.sq --baseline .stury-baseline.json --report github config/*.yaml

# Cap reported findings per file with --max-errors
stury check --sq -f rules.sq --max-errors 5 config/*.yaml

# Pass parameters and lookup tables
stury check --sq -f rules.sq --argjson min_replicas 2 --with owners=docs/demo/files/owners.csv services.yaml
```

### Multi-record framing

`stury check --sq` shares the same record-framing pipeline as `stury check --schema`:

- **Framed streams** (NDJSON, `--seq`, multi-doc YAML `---`, concatenated JSON, CBOR/MessagePack sequences, `.bstury`) evaluate the `check` program once per record/document, remapping each finding's `line`, `column`, and byte `offset` to its exact position in the input file (while keeping `--max-errors` capped per file).
- **Slurped mode (`-s` / `--slurp`)** collects all framed records into a single array exposed via `inputs` (and `input`) so cross-record checks run once per file.
- **Single-document and tabular formats** (JSON, TOML, single YAML, XML, CSV/TSV, Parquet, Arrow, XLSX/ODS) evaluate once per file as usual.

### Output formats and baselines

`stury check --sq` routes through stury's unified check/baseline/report pipeline (identical to `stury check --schema`):

- **`--report lines` (default):** Prints findings to **stderr** in standard editor-clickable format:
  - Text formats: `file:line:col: error: <message>` (or `warning: <message>`)
  - Binary formats: `file:offset <N>: error: <message>`
  - Synthetic targets without location: `file: error: <message>`
- **`--report json`:** Writes stury's unified version-1 JSON report to **stdout** (`version`, `summary: { total, errors, warnings, baselined, new, truncated? }`, and `diagnostics: [...]` with `code: "sq.check" | "sq.warning"`, `severity`, `message`, `file`, `line`, `column`, `pointer`, `fingerprint`, and `sq` location fields `offset`, `length`, `format`):
  ```json
  {
    "version": 1,
    "summary": {
      "total": 1,
      "errors": 1,
      "warnings": 0,
      "baselined": 0,
      "new": 1
    },
    "diagnostics": [
      {
        "code": "sq.check",
        "severity": "error",
        "message": "service 'worker' replicas must be an integer >= 1",
        "file": "docs/demo/files/services.yaml",
        "line": 10,
        "column": 15,
        "pointer": "/services/1/replicas",
        "schema_path": "",
        "fingerprint": "...",
        "offset": 148,
        "length": 3,
        "format": "yaml"
      }
    ]
  }
  ```
- **`--report sarif | github | gitlab | junit`:** Emits SARIF v2.1.0, GitHub Actions annotations (`::error`/`::warning`), GitLab Code Quality JSON, or JUnit XML.
- **`--baseline FILE`, `--update-baseline FILE`, `--no-baseline`, `--baseline-root DIR`:** Suppresses existing findings by line- and offset-independent SHA-256 fingerprint across all `--report` formats (including `[check].baseline` in `stury.toml`); `--max-errors` applies after baseline suppression so baselined findings never mask new failures.
- **`--max-errors N`:** Stops reporting after `N` active findings per file (sets `summary.truncated: true` in JSON reports).
- **`--explain-config`:** Prints active `stury.toml` config and per-file resolved policy to stderr.

### Exit codes

| Exit code | Meaning |
| --- | --- |
| `0` | All files parsed cleanly and no `error`-severity findings (or shape failures) occurred (`warn`-only findings still exit `0`). |
| `1` | One or more `assert` (`error`) findings or `shape` validation failures occurred. |
| `2` | Usage error, invalid flag combination, or unreadable input/program file. |
| `3` | `sq` compile error (syntax, scope, category, or `--sq-shadowing-keywords` violation). |
| `5` | Input parse error, runtime evaluation error, or resource budget exceeded. |

> **Note:** `stury check --sq` cannot be combined with `check --filter`; put both your `shape` contracts and `check { ... }` rules in one `.sq` program and run `stury check --sq [-f rules.sq]`.
