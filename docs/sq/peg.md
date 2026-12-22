# Parsing Expression Grammars (`~peg{ ... }`)

Custom configs, diffs, and multi-line logs don't fit JSON, YAML, or TOML, and regex breaks as soon as blocks nest or delimiters must balance. `~peg{ ... }` compiles a grammar inline inside `sq`, turns text into typed values with `loc()` line/column provenance, and feeds them directly into `for`, `group`, `match`, `check`, and `--to yaml/csv/toml/parquet`:

```sh
printf '# edge proxy\nserver {\n  listen 8080;\n  location /api {\n    proxy_pass http://backend:9000;\n    proxy_buffering off;\n  }\n}\n' \
| stury -R -s --sq '
let nginx = ~peg##{
  %skip     := [ \t]+
  file      <- _ws @[ (stmt _ws)* ] !.
  stmt      <- block / directive
  block     <- { kind = "block", name: ident, args: @[ arg* ], "{" _ws body: @[ (stmt _ws)* ] "}" }
  directive <- { kind = "directive", name: ident, args: @[ arg+ ] ";" }
  ident     := [a-zA-Z_][a-zA-Z0-9_-]*
  arg       <- num / bool_kw / dquoted / squoted / bare
  num       := [0-9]+ ![^\s;{}#"'] :int
  bool_kw   := ("on" / "off") ![^\s;{}#"'] :bool
  dquoted   := "\"" <~r/(?:[^"\\]|\\.)*/> "\""
  squoted   := "'" <~r/(?:[^'\\]|\\.)*/> "'"
  bare      := [^\s;{}#"']+
  _ws       := ([ \t\r\n] / "#" [^\n]*)*
}##;
let cfg = parse(raw(input), nginx);
[for srv in cfg[*] where matches(srv, ~p{ kind: "block", name: "server" }) {
  for loc_blk in srv.body[*] where loc_blk.name == "location" {
    for d in loc_blk.body[*] where d.name == "proxy_pass" {
      yield { route: loc_blk.args[0], target: d.args[0], line: loc(d).line }
    }
  }
}]
' --to yaml
```

```yaml
- route: /api
  target: http://backend:9000
  line: 5
```

**When to pick `~r/.../` vs `~peg{ ... }`:**
- Flat lines, single-line logs, or string replacements -> `~r/.../` (with [typed regex fragments](patterns-and-search.md#composable-typed-regex-fragments)).
- Nested blocks, balanced delimiters, multi-line records, or custom file formats -> `~peg{ ... }`.
- Mix both when useful: `~peg` rules accept anchored `~r/.../flags` terminals for fast token scanning.

---

## The mental model

### Rules (`<-`, `:=`, `_name`) and `%skip`

- **`name <- expr` (syntax rule):** Inserts `%skip` between sequence terms and compound repetitions (not inside bare character-class or `.` loops such as `[0-9]+` or `[^\s]+`); on full matches, `%skip` also wraps a syntax entry rule. Emits an object when `expr` has top-level `k: e` / `k = lit` fields, or the matched string if it has only terminals.
- **`name := expr` (lexical rule):** Disables `%skip` inside its body (use for multi-part tokens like `num := '-'? [0-9]+ ('.' [0-9]+)?`). Emits the matched string unless it has an explicit emitter (`<...>`, `:int`, `{...}`, `@[...]`).
- **`_name <- expr` / `_name := expr` (silent rule):** Matches and consumes input without emitting into an enclosing `{...}` or `@[...]`.
- **No default `%skip`:** Nothing is skipped unless you define `%skip := ...` (always lexical). The first non-`%skip` rule is the entry rule (overridable with `{ rule: 'name' }`).

### Explicit tree building

Bare terminals (`'{'`, `';'`, `[a-z]+`, `.`, `~r/.../`) and lookahead (`&e`, `!e`) are **silent** on their own — punctuation matches without polluting the tree. That is why `@[ [a-z]+ ]` returns `[]`; wrap tokens in `<[a-z]+>`, a coercion (`[a-z]+ :str`), a field (`k:...`), or a non-silent rule.

- **`{ k: e, k = lit }`** builds an object (commas optional; unkeyed emissions ignored). Optional fields (`k: e?` or `k: e{0,1}`) omit key `k` when unmatched. `k = lit` sets a constant string, number, boolean, or `null` field.
- **`@[ ... ]`** builds an array from every non-silent child emitted inside it. (`[ ... ]` is always a character class.)
- **`< ... >`** captures an atomic string span: disables `%skip` inside and collapses inner captures into one string.

### Typed coercions and backtracking

Coercions validate a matched span and convert it to a native scalar: `:int` (signed base-10), `:float` (decimal/scientific), `:bool` (case-insensitive `true`/`false`/`on`/`off`/`yes`/`no`), `:null` (case-insensitive `null`/`nil`/`none`/`~`), and `:str`.

If the matched text fails coercion, the rule **backtracks** to the next `/` choice, letting typed branches cascade ahead of a string fallback:

> To run any standalone `sq` snippet below without an input file, pass `-n` (`stury -n --sq '...'`).

```sq
let g = ~peg{
  %skip := [ \t]+
  items <- @[ item+ ] !.
  item  <- tok :int / tok :bool / tok :null / tok
  tok   := [^\s]+
};
parse('42 on ~ 42px offline', g)
# -> [42, true, null, "42px", "offline"]
```

Leave a space before `:` when coercing a rule call (`tok :int`), otherwise `tok:int` parses as an object field `tok` calling rule `int`. At the end of a flat sequence (`num := '-'? [0-9]+ ('.' [0-9]+)? :float`), the coercion applies to the whole sequence.

### Delimiters

- **`~peg{ ... }`** tracks balanced `{` and `}` (ignoring strings, `[...]` classes, `#` comments, and `~r/.../`).
- **`~peg#{ ... }#`**, **`~peg##{ ... }##`**, ... scan raw bytes until `}` followed by the same number of `#` characters. Use `~peg#{ ... }#` for literal `{`/`}`, and `~peg##{ ... }##` when the grammar body itself contains `}#` (such as `[^\s;{}#"]` in the nginx example above).

```sq
let braces = ~peg#{ blk <- '{' body: [^{}]+ '}' }#;
let hashes = ~peg##{ tag <- '}#' name: [a-z]+ }##;
[parse('{ok}', braces).body, parse('}#done', hashes).name]
# -> ["ok", "done"]
```

---

## Cookbook

For standalone plain-text files, pass `-R -s --sq` so `raw(input)` holds the whole file with file/line provenance.

### 1. Checking nginx configs (`site.conf` directly and Kubernetes `ConfigMap`)

Validate an embedded `nginx.conf: |` inside a Kubernetes YAML `ConfigMap` — `assert on d:` propagates origin from the YAML block scalar and points to the exact line in the YAML file:

```sh
printf 'apiVersion: v1\nkind: ConfigMap\ndata:\n  nginx.conf: |\n    server {\n      listen 80;\n      proxy_pass http://insecure;\n    }\n' \
| stury check --from yaml --sq '
let nginx = ~peg##{
  %skip     := [ \t]+
  file      <- _ws @[ (stmt _ws)* ] !.
  stmt      <- block / directive
  block     <- { name: ident, args: @[ arg* ], "{" _ws body: @[ (stmt _ws)* ] "}" }
  directive <- { name: ident, args: @[ arg+ ] ";" }
  ident     := [a-zA-Z_][a-zA-Z0-9_-]*
  arg       <- dquoted / squoted / bare
  dquoted   := "\"" <~r/(?:[^"\\]|\\.)*/> "\""
  squoted   := "'" <~r/(?:[^'\\]|\\.)*/> "'"
  bare      := [^\s;{}#"']+
  _ws       := ([ \t\r\n] / "#" [^\n]*)*
}##;
let cfg = parse(input.data["nginx.conf"], nginx);
check {
  for srv in cfg[*] where srv.name == "server" {
    for d in srv.body[*] where d.name == "proxy_pass" {
      assert on d: starts_with(d.args[0], "https://") else "proxy_pass must use https"
    }
  }
}
'
```

```text
<stdin>:7:7: error: proxy_pass must use https (at /0/body/1)
```

To check a standalone `site.conf` file with the same rules, replace `input.data["nginx.conf"]` with `raw(input)` and run `stury check --sq -f check-nginx.sq site.conf` — `stury check --sq` detects raw-only programs automatically, so `-R` is not needed.

### 2. Unified git diff (`--to csv`)

`file_blk*` lets empty diffs return `[]`, `[^\r\n]*` before `_nl` handles CRLF cleanly, and the silent `_noeol` choice drops `\ No newline at end of file` markers without emitting a bogus row:

```sh
printf 'diff --git a/app.go b/app.go\n--- a/app.go\n+++ b/app.go\n@@ -1,3 +1,4 @@\n line1\n-old\n+new1\n+new2\n line3\n\\ No newline at end of file\ndiff --git a/README.md b/README.md\n--- a/README.md\n+++ b/README.md\n@@ -10,2 +10,1 @@\n keep\n-drop\n' \
| stury -R -s --sq '
let git_diff = ~peg{
  diff      <- @[ file_blk* ] !.
  file_blk  <- {
    "diff --git " old: path_tok " " new: path_tok _nl_eof
    _meta*
    ("--- " [^\r\n]* _nl_eof "+++ " [^\r\n]* _nl_eof hunks: @[ hunk* ])?
  }
  _meta     := !("diff --git " / "--- ") ([^\r\n]+ _nl_eof / _nl)
  hunk      <- {
    "@@ -" old_start: uint ("," old_len: uint)?
    " +"   new_start: uint ("," new_len: uint)?
    " @@" [^\r\n]* _nl_eof
    lines: @[ hunk_line* ]
  }
  hunk_line <- { op: <[+\- ]>, text: line_val _nl_eof } / _noeol
  _noeol    := "\\ No newline at end of file" _nl_eof
  path_tok  := [^\r\n ]+
  uint      := [0-9]+ :int
  line_val  := [^\r\n]*
  _nl       := "\r"? "\n"
  _nl_eof   := _nl / !.
};
let files = parse(raw(input), git_diff);
[group f in files[*] by path = f.new into fs {
  let adds = count(for x in fs[*] { for h in x.hunks[*] { for l in h.lines[*] where l.op == "+" { yield l } } });
  let dels = count(for x in fs[*] { for h in x.hunks[*] { for l in h.lines[*] where l.op == "-" { yield l } } });
  yield { path, adds, dels, first_hunk_line: loc(first(fs).hunks[0]).line ?? null }
}]
' --to csv
```

```csv
path,adds,dels,first_hunk_line
b/app.go,2,1,4
b/README.md,0,1,14
```

### 3. Multi-line logs with embedded JSON

Combine `search(raw(input), g)` with a recursive balanced-brace `json_obj` rule and `try_decode(..., 'json')` to pull out nested, multi-line JSON payloads (even with `{brace}` inside strings) while skipping continuation lines:

```sh
printf '2026-01-01T10:00:00Z INFO startup {"port":8080,"tls":true}\n2026-01-01T10:00:01Z WARN retry without json\n  detail: waiting 5s\n2026-01-01T10:00:02Z ERROR crash {\n  "code": 500,\n  "nested": {"ok": false, "note": "bad {brace}"}\n}\n' \
| stury -R -s --sq '
let log_entry = ~peg{
  entry    <- { ts: ~r/\d{4}-\d{2}-\d{2}T\S+/, " ", level: [A-Z]+, " ", msg: <[^\n{]+>, payload: json_obj? }
  json_obj := "{" (json_str / [^{}"] / json_obj)* "}"
  json_str := "\"" ~r/(?:[^"\\]|\\.)*/ "\""
};
[for m in search(raw(input), log_entry) {
  yield {
    ts:    m.value.ts,
    level: m.value.level,
    msg:   trim(m.value.msg),
    data:  try_decode(m.value.payload, "json") ?? null,
    line:  m.loc.line,
  }
}]
'
```

```json
[
  { "ts": "2026-01-01T10:00:00Z", "level": "INFO", "msg": "startup", "data": { "port": 8080, "tls": true }, "line": 1 },
  { "ts": "2026-01-01T10:00:01Z", "level": "WARN", "msg": "retry without json", "data": null, "line": 2 },
  { "ts": "2026-01-01T10:00:02Z", "level": "ERROR", "msg": "crash", "data": { "code": 500, "nested": { "ok": false, "note": "bad {brace}" } }, "line": 4 }
]
```

### 4. Recursive S-expressions

`def` in `sq` is non-recursive, so let `~peg` handle arbitrary nesting and destructure the resulting arrays with `match`:

```sh
printf '; service rules\n(service "api" (port 8080) (tls true))\n(service "worker" (port 9090))\n(math (+ 10 (* 3 4)))\n' \
| stury -R -s --sq '
let sexp = ~peg{
  %skip := ([ \t\r\n] / ";" [^\n]*)+
  doc   <- @[ expr* ] !.
  expr  <- list / num / str / bool / sym
  list  <- "(" @[ expr* ] ")"
  num   := "-"? [0-9]+ ("." [0-9]+)? ![^()\s";] :float
  str   := "\"" <~r/(?:[^"\\]|\\.)*/> "\""
  bool  := ("true" / "false") ![^()\s";] :bool
  sym   := [^()\s";]+
};
[for form in parse(raw(input), sexp)[*] {
  yield match form {
    ["service", name, ["port", port], ["tls", tls]] -> { kind: "service", name, port, tls },
    ["service", name, ["port", port]]               -> { kind: "service", name, port, tls: false },
    ["math", ["+", a, ["*", b, c]]]                 -> { kind: "math", result: a + b * c },
    _ -> { kind: "other", raw: form },
  }
}]
'
```

```json
[
  { "kind": "service", "name": "api", "port": 8080, "tls": true },
  { "kind": "service", "name": "worker", "port": 9090, "tls": false },
  { "kind": "math", "result": 22 }
]
```

---

## Using grammars across `sq`

- **`parse(text, g[, opts])` / `try_parse(text, g[, opts])`:** `opts` accepts `{ rule: 'name', partial: bool }` (defaults: first non-`%skip` rule, `partial: false`). On mismatch, `parse` raises a runtime error naming the furthest failure location and rule (e.g. `PEG parse failed at line 2, col 3 (rule 'num')`). `try_parse` returns `absent` on mismatch or non-string/`absent` input — composing with `??` and auto-mapping over sequences (`try_parse(seq, g)`) — while still raising budget and invalid-option errors.
- **`matches(subject, g)`:** Whole-string recognition without allocating a parse tree (`false` for non-strings and `absent`).
- **`search(subject, g[, opts])`:** Scans strings, `raw(input)`, or document string leaves (`{ scope: 'tree' }` matches whole leaves), skipping non-starting bytes via a compiled `FIRST` byte set. Each hit has `{ kind: 'text', value, offset, length, captures, loc }` (plus `node`/`path` on trees; `captures` mirrors top-level keys of object `value`; honors `scope`, `max_matches`, `overlap`, `comments`).
- **`match` arms:** Inline `~peg{ ... }` / `~peg#{ ... }#` literals bind top-level `k: e` and `k = lit` fields directly into guards and bodies (unmatched optionals bind `absent`; works in `or`-patterns with matching names, including alongside `~r/.../`). To match a `let`-bound grammar variable `g`, use a guard: `x if matches(x, g) -> parse(x, g)`.
- **Provenance & export:** `type(g)` is `'grammar'`. `parse()` returns a native document (`format: "peg"`) whose nodes carry `loc()` (1-based `line` and `column` plus byte `offset`, propagating origin from `raw(input)` or document string fields; the root node starts after leading `%skip` matching JSON/YAML/TOML, while `raw(root)` covers the full input span; synthetic `k = lit` fields have no input span so `loc()` returns `absent`). Outputs convert via `--to json/yaml/toml/csv/parquet` (`--to toml` requires an object root).
- **Direct embedding in `jq` and `SQL`:** `~peg{ ... }`, `~peg#{ ... }#`, and `~peg("...")` are also registered as a cross-language `Embed_Lang` (parses string input with the entry rule, raising a `line, col` error on mismatch or non-string input; SQL scalar position propagates `NULL`). Wrap in `try ~peg{ ... }` in jq for fallible parsing, `UNNEST(~peg{ ... }(col))` in SQL for array roots, or `~sq{ ... }` when you need `search()`, `try_parse()`, or `{ rule, partial }`.

```sq
let kv = ~peg{
  pair <- { k: [a-z_]+, '=', v: num }
  num  := [0-9]+ :int
};
def route(s) = match s {
  ~peg{ r <- { m: ('GET' / 'POST'), ' ', p: [^ ]+, (' ' c: [0-9]+ :int)? } }
    if present(c) and c >= 500 -> f'err:{m}:{p}:{c}',
  ~peg{ r <- { m: ('GET' / 'POST'), ' ', p: [^ ]+, (' ' c: [0-9]+ :int)? } }
    -> f'ok:{m}:{p}:{c ?? 0}',
  ~peg{ r <- { tag: [a-z]+ } } or ~r/^#(?<tag>[a-z]+)$/ -> f'tag:{tag}',
  _ -> 'other',
};
{
  parsed:  parse('port=8080', kv),
  subrule: parse('42', kv, { rule: 'num' }),
  prefix:  parse('port=9000 extra', kv, { partial: true }),
  stream:  collect(try_parse(['a=1', 'bad', 'b=2'][*], kv)),
  ok:      matches('x=7', kv),
  found:   [for m in search('noise a=1 b=22', kv) { yield m.captures }],
  routes:  collect(route(['GET /ok 200', 'POST /pay 503', 'GET /ping', '#release'][*])),
}
```

```json
{
  "parsed": { "k": "port", "v": 8080 },
  "subrule": 42,
  "prefix": { "k": "port", "v": 9000 },
  "stream": [{ "k": "a", "v": 1 }, { "k": "b", "v": 2 }],
  "ok": true,
  "found": [{ "k": "a", "v": 1 }, { "k": "b", "v": 22 }],
  "routes": ["ok:GET:/ok:200", "err:POST:/pay:503", "ok:GET:/ping:0", "tag:release"]
}
```

---

## Reference, limits, and gotchas

### Operators (highest to lowest precedence) and terminals

| Syntax | Meaning |
| --- | --- |
| `( e )` | Grouping |
| `e?`, `e*`, `e+`, `e{m}`, `e{m,}`, `e{m,n}` | Greedy quantifiers (bounds `0..1024`) |
| `e :type` | Scalar coercion (`:int`, `:float`, `:bool`, `:null`, `:str`) |
| `&e`, `!e` | Zero-width positive/negative lookahead (`!.` matches EOF) |
| `k: e`, `k = lit` | Object field capture / constant field (in `<-` rules) |
| `e1 e2` / `e1 / e2` | Sequence (with implicit `%skip` in `<-`) / ordered choice |
| `'lit'` / `"lit"` | String literals inside `~peg` grammars (`'` decodes `''` and `\n \r \t \' \\` — unlike `sq`'s raw `'...'` strings; `"` adds `\0`, `\xHH`, `\uXXXX`, `\u{H+}`) |
| `[class]` / `[^class]` / `.` | UTF-8 character class (ranges, `\d \D \s \S \w \W`, escapes) / any UTF-8 codepoint |
| `~r/pat/flags` | Anchored Oniguruma regex terminal (`i`, `m`, `s`, `x` flags; shares `--max-steps`) |

Comments start with `#` to end of line; `;` between rules is optional.

### Static checks and runtime budgets

- **Compile-time checks:** Every `~peg` literal compiles once with `line:col` errors. Direct and mutual left recursion (reporting the cycle path) and empty-matching loops (`e*`, `e+`, `e{m,}`) are rejected statically. Compile limits: 512 rules, 16,384 bytecode instructions, 64 nesting levels, repeat bounds `0..1024`.
- **Runtime safety:** Execution runs on an iterative bytecode VM (no native stack overflow) with a bounded selective memo cache (at most 320 KiB, scaled down under tight `--max-memory`) and a default step safeguard of `10,000,000` VM steps (matching the `10,000,000` total non-linear regex retry safeguard across start positions). All operations enforce `--max-steps` (which overrides the default both tighter and looser), `--max-depth` (grammar call frames), `--max-nodes`, `--max-memory`, and cancellation.
- **Planner & threads:** `parse(raw(input), g)` and `search(raw(input), g)` skip full-DOM parsing; compiled grammars are immutable and thread-safe under `--threads N`.

### Gotchas

- **Field capture `k: e` binds one term, not a sequence:** `key: [A-Za-z_][A-Za-z0-9_]*` captures only `[A-Za-z_]` (one character). Group with parentheses (`key: ([A-Za-z_][A-Za-z0-9_]*)`) or name a lexical rule (`ident := [A-Za-z_][A-Za-z0-9_]*` and `key: ident`).
- **Bare terminals in `@[...]` are silent:** `@[ [a-z]+ ]` yields `[]`. Wrap in `<[a-z]+>`, a coercion, or a rule.
- **Space before `:type` on rule calls:** Write `tok :int`, not `tok:int` (which parses as field `tok` calling rule `int`).
- **Grammars containing `{` or `}`:** Use raw delimiters `~peg#{ ... }#` (or `~peg##{ ... }##` if the body contains `}#`) so a literal brace does not close the grammar prematurely.
- **Negated classes across lines:** Exclude `\r\n` (e.g. `[^=\r\n]+`) in line-oriented rules so a missing delimiter cannot scan into following lines.
- **Inline `~peg` in `match` arms:** `match` requires an inline literal so captures bind statically; for a `let`-bound `g`, use `x if matches(x, g) -> parse(x, g)`.
- **`--to toml` needs an object root:** Wrap top-level parsed arrays in `{ items: ... }` before exporting to TOML.
- **CRLF files:** Match `[^\r\n]*` (not `[^\n]*`) before `_nl := '\r'? '\n'`, otherwise `[^\n]*` consumes `\r`.

---

## See also

- [Patterns and Universal Search](patterns-and-search.md) — `match`, `matches()`, `~r/.../`, `~g/.../`, `~p{ ... }`, `search()`, `raw()`, and `loc()`
- [Builtins Reference](builtins.md) — `parse()`, `try_parse()`, `matches()`, `search()`, `decode()`, `try_decode()`, and `type()`
- [Shapes and Declarative Checks](shapes-and-check.md) — `check { assert on ... }` rules and diagnostic reports
- [Design Decisions](design-decisions.md) — PEG VM and language design rationale
