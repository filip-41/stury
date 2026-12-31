# Parsing Expression Grammars (`~peg{ ... }`)

Custom configs, diffs, and multi-line logs rarely fit JSON, YAML, or TOML, and regular expressions break down once blocks nest or delimiters must balance. `~peg{ ... }` compiles a cut-bounded LPEG grammar inline inside `sq` (or standalone via `stury --peg`), turns unstructured text into typed values, and feeds them directly into `for`, `group`, `match`, `check`, and `--to yaml/csv/toml/parquet`:

```sh
printf '# edge proxy\nserver {\n  listen 8080;\n  location /api {\n    proxy_pass http://backend:9000;\n    proxy_buffering off;\n  }\n}\n' \
| stury --sq -R -s --to yaml '
let nginx = ~peg##{
  %skip     := ([ \t\r\n] / "#" [^\n]*)+
  file      <- @[ stmt* ] !.
  stmt      <- block / directive
  block     <- { kind = "block", name: ident, args: @[ arg* ], "{" body: @[ stmt* ] "}" }
  directive <- { kind = "directive", name: ident, args: @[ arg+ ] ";" }
  ident     := [a-zA-Z_][a-zA-Z0-9_-]*
  arg       <- num / dquoted / squoted / bare
  num       := [0-9]+ ![^\s;{}#"'\''] :int
  dquoted   := "\"" ("\\" . / [^"\\])* :str "\""
  squoted   := "'"'"'" ("\\" . / [^'"'"'\\])* :str "'"'"'"
  bare      := [^\s;{}#"'\'']+ :str
}##;
let cfg = parse(input, nginx);
[for srv in cfg[*] where matches(srv, ~p{ kind: "block", name: "server" }) {
  for loc_blk in srv.body[*] where loc_blk.name == "location" {
    for d in loc_blk.body[*] where d.name == "proxy_pass" {
      yield { route: loc_blk.args[0], target: d.args[0] }
    }
  }
}]
'
```

```yaml
-
  route: /api
  target: http://backend:9000
```

**When to pick `~r/.../` vs `~peg{ ... }`:**

- Flat lines, single-line logs, or string replacements → `~r/.../` (with [composable typed regex fragments](patterns-and-search.md#composable-typed-regex-fragments)).
- Nested blocks, balanced delimiters, multi-line records, or custom file formats → `~peg{ ... }`.
- Mix both when useful: `~peg` rules accept anchored regex terminals (`~r/.../flags` or `/.../flags`) and Grok pattern atoms (`%{PATTERN[:name[:type]]}`).

---

## The mental model

### Rules (`<-`, `:=`, `_name`) and `%skip`

- **`name <- expr` (syntax rule):** Inserts `%skip` between sequence terms and compound repetitions (not inside bare character-class or `.` loops such as `[0-9]+` or `[^\s]+`); on full matches, `%skip` also wraps a syntax entry rule. Supports object construction (`{ ... }`), field captures (`k: e`, `k = lit`, `(?<name[:type]>...)`), and Grok named captures (`%{PAT:name[:type]}`).
- **`name := expr` (lexical rule):** Disables `%skip` inside its body (use for multi-part tokens like `num := '-'? [0-9]+ ('.' [0-9]+)?`). Field captures and `{ ... }` are rejected inside `:=` rules.
- **`_name <- expr` / `_name := expr` (silent rule):** Convention for helper/whitespace rules.
- **No default `%skip`:** Nothing is skipped unless you define `%skip := ...` (always lexical). The first non-`%skip` rule is the entry rule (overridable with `{ rule: "name" }`).

### Explicit tree building

Bare terminals (`'{'`, `';'`, `[a-z]+`, `.`, `~r/.../u`) and lookahead (`&e`, `!e`) match without emitting captures on their own so punctuation does not pollute the tree.

- **`{ k: e, k = lit }`** builds an object (commas optional). Optional fields (`k: e?` or `k: e{0,1}`) omit key `k` or capture empty when unmatched. `k = lit` sets a constant string, integer, float, boolean, or `null` field.
- **`(?<name>e)` / `(?<name:type>e)`** is an alternate named field capture form (with optional scalar coercion) permitted in syntax (`<-`) rules.
- **`@[ ... ]`** builds an array from every capture emitted inside it. (`[ ... ]` is always a character class.) When a rule choice inside `@[ ... ]` mixes capture-emitting branches (objects, lists, coerced scalars) with plain string tokens, add `:str` on the plain string branches so they emit into the array.
- **`< ... >`** suppresses `%skip` inside its body, capturing an atomic lexical span.

### Typed coercions and backtracking

Coercions validate a matched span and convert it to a native scalar:

| Coercion | Aliases | Parses |
| --- | --- | --- |
| `:int` | `:i64` | Signed base-10 64-bit integer |
| `:float` | `:f64` | Finite IEEE 754 floating-point number |
| `:bool` | — | Case-insensitive `true` / `false` |
| `:date` | — | ISO-8601 calendar date (`YYYY-MM-DD`, native date value) |
| `:timestamp` | `:ts` | ISO-8601 / RFC 3339 timestamp (native timestamp value) |
| `:null` | — | Case-insensitive `null` |
| `:str` | `:string` | Explicit UTF-8 string capture |

If the matched text fails coercion, the rule **backtracks** to the next `/` choice, letting typed branches cascade ahead of a string fallback:

> To run any standalone `sq` snippet below without an input file, pass `--sq -n` (`stury --sq -n '...'`).

```sq
let g = ~peg{
  %skip := [ \t]+
  items <- @[ item+ ] !.
  item  <- (tok :int) / (tok :bool) / (tok :null) / (tok :str)
  tok   := [^\s]+
};
parse("42 true null 42px", g)
# -> [42, true, null, "42px"]
```

Leave a space before `:` when coercing a rule call (`tok :int`), otherwise `tok:int` parses as an object field `tok` calling rule `int`. At the end of a flat sequence (`num := '-'? [0-9]+ ('.' [0-9]+)? :float`), the coercion applies to the whole sequence.

### Cuts (`^` / `~`) and Grok atoms (`%{...}`)

- **Cuts (`^` or `~`):** Commit the innermost enclosing `/` choice so backtracking does not retry later alternatives after a committed prefix. The compiler also inserts automatic LL(1) cuts whenever choice alternatives have disjoint `FIRST` byte sets.
- **Grok atoms (`%{PATTERN}`, `%{PATTERN:name}`, `%{PATTERN:name:type}`):** Expand built-in Grok patterns (`IPV4`, `IPV6`, `IP`, `INT`, `NUMBER`, `WORD`, `DATA`, `GREEDYDATA`, `UUID`, `TIMESTAMP_ISO8601`, `URIPATH`, `HTTPDATE`, etc.) at compile time with optional named field capture and type coercion:

```sq
let g = ~peg{
  line <- { ip: %{IPV4}, " ", (?<method>[A-Z]+), " ", (?<status:int>[0-9]+) }
};
parse("10.0.0.1 GET 200", g)
# -> {"ip": "10.0.0.1", "method": "GET", "status": 200}
```

### Delimiters

- **`~peg{ ... }`** tracks balanced `{` and `}` (ignoring strings, `[...]` classes, `#` comments, and regexes).
- **`~peg#{ ... }#`**, **`~peg##{ ... }##`**, … scan raw bytes until `}` followed by the same number of `#` characters. Use `~peg#{ ... }#` for literal `{`/`}`, and `~peg##{ ... }##` when the grammar body itself contains `}#` (such as `[^\s;{}#"]` in the nginx example above).

```sq
let braces = ~peg#{ blk <- '{' body: [^{}]+ '}' }#;
let hashes = ~peg##{ tag <- '}#' name: [a-z]+ }##;
[parse('{ok}', braces).body, parse('}#done', hashes).name]
# -> ["ok", "done"]
```

---

## Cookbook

For standalone plain-text files, pass `-R -s` so `input` holds the whole file as a string (or omit `-s` with `--peg` to stream line by line).

### 1. Checking nginx configs inside a Kubernetes `ConfigMap`

Validate an embedded `nginx.conf: |` block inside YAML with `stury check --sq`:

```sh
printf 'apiVersion: v1\nkind: ConfigMap\ndata:\n  nginx.conf: |\n    server {\n      listen 80;\n      proxy_pass http://insecure;\n    }\n' \
| stury check --from yaml --sq '
let nginx = ~peg##{
  %skip     := ([ \t\r\n] / "#" [^\n]*)+
  file      <- @[ stmt* ] !.
  stmt      <- block / directive
  block     <- { name: ident, args: @[ arg* ], "{" body: @[ stmt* ] "}" }
  directive <- { name: ident, args: @[ arg+ ] ";" }
  ident     := [a-zA-Z_][a-zA-Z0-9_-]*
  arg       <- dquoted / squoted / bare
  dquoted   := "\"" ("\\" . / [^"\\])* :str "\""
  squoted   := "'"'"'" ("\\" . / [^'"'"'\\])* :str "'"'"'"
  bare      := [^\s;{}#"'\'']+ :str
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
<stdin>: error: proxy_pass must use https
```

### 2. Unified git diff (`--to csv`)

`file_blk*` lets empty diffs return `[]`, `[^\r\n]*` before `_nl` handles CRLF cleanly, and the `_noeol` choice ignores `\ No newline at end of file` markers:

```sh
printf 'diff --git a/app.rs b/app.rs\n--- a/app.rs\n+++ b/app.rs\n@@ -1,3 +1,4 @@\n line1\n-old\n+new1\n+new2\n line3\n' \
| stury --sq -R -s --to csv '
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
let files = parse(input, git_diff);
[group f in files[*] by path = f.new into fs {
  let adds = count(for x in fs[*] { for h in x.hunks[*] { for l in h.lines[*] where l.op == "+" { yield l } } });
  let dels = count(for x in fs[*] { for h in x.hunks[*] { for l in h.lines[*] where l.op == "-" { yield l } } });
  yield { path, adds, dels }
}]
'
```

```csv
path,adds,dels
b/app.rs,2,1
```

### 3. Multi-line logs with embedded JSON

Combine `search(input, g)` with a recursive balanced-brace `json_obj` rule to pull out nested, multi-line JSON payloads (even with `{brace}` inside strings) while skipping continuation lines:

```sh
printf '2026-01-01T10:00:00Z INFO startup {"port":8080,"tls":true}\n2026-01-01T10:00:01Z WARN retry without json\n  detail: waiting 5s\n2026-01-01T10:00:02Z ERROR crash {\n  "code": 500,\n  "nested": {"ok": false, "note": "bad {brace}"}\n}\n' \
| stury --sq -R -s '
let log_entry = ~peg{
  entry    <- { ts: ~r/\d{4}-\d{2}-\d{2}T\S+/u, " ", level: [A-Z]+, " ", msg: <[^\n{]+>, payload: json_obj? }
  json_obj := "{" (json_str / [^{}"] / json_obj)* "}"
  json_str := "\"" ("\\" . / [^"\\])* "\""
};
[for m in search(input, log_entry) {
  yield {
    ts:      m.value.ts,
    level:   m.value.level,
    msg:     trim(m.value.msg),
    payload: if m.value.payload == "" then null else m.value.payload,
    offset:  m.offset,
  }
}]
'
```

### 4. Recursive S-expressions

Use `~peg` to parse arbitrary nested S-expressions into arrays and destructure them with `match`:

```sh
printf '; service rules\n(service "api" (port 8080) (tls true))\n(service "worker" (port 9090))\n(math (+ 10 (* 3 4)))\n' \
| stury --sq -R -s -c '
let sexp = ~peg{
  %skip := ([ \t\r\n] / ";" [^\n]*)+
  doc   <- @[ expr* ] !.
  expr  <- list / num / str / bool / sym
  list  <- "(" @[ expr* ] ")"
  num   := "-"? [0-9]+ ("." [0-9]+)? ![^()\s";] :float
  str   := "\"" ("\\" . / [^"\\])* :str "\""
  bool  := ("true" / "false") ![^()\s";] :bool
  sym   := [^()\s";]+ :str
};
[for form in parse(input, sexp)[*] {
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
[{"kind":"service","name":"api","port":8080,"tls":true},{"kind":"service","name":"worker","port":9090,"tls":false},{"kind":"math","result":22}]
```

### 5. Standalone `--peg` CLI mode

For line-oriented log extraction directly into JSON, CSV, Parquet, or terminal tables without wrapping in `sq`, use `stury -R --peg`:

```sh
stury -R --peg --to table 'line <- { ip: %{IPV4}, " ", method: [A-Z]+, " ", status: [0-9]+ :int }' access.log
```

---

## Using grammars across `sq`

- **`parse(text, g[, opts])` / `try_parse(text, g[, opts])`:** `opts` accepts `{ rule: "name", partial: bool }` (defaults: first non-`%skip` rule, `partial: false`). On mismatch, `parse` raises a runtime error; `try_parse` returns `absent` on mismatch or non-string/`absent` input (composing naturally with `??`).
- **`matches(subject, g)`:** Whole-string check returning `bool` (`false` for non-strings and `absent`).
- **`search(subject, g[, opts])`:** Scans strings or document string leaves (`scope: "values" | "keys" | "all"`, `rule`, `max_matches`, `overlap`, `comments`). Each hit has `{ kind: "text", value, path, offset, length, captures }`, where `value` is the parsed result and `captures` mirrors `value` when it is an object (else `{}`).
- **`match` arms:** Inline `~peg{ ... }` / `~peg#{ ... }#` literals bind top-level named fields directly into guards and arm bodies (unmatched optionals bind `absent`; works in `or`-patterns with matching binding names). To match a `let`-bound grammar variable `g`, use a guard: `x if matches(x, g) -> parse(x, g)`.
- **Introspection:** `type(g)` returns `"grammar"`.

```sq
let kv = ~peg{
  pair <- { k: [a-z_]+, '=', v: num }
  num  := [0-9]+ :int
};
def route(s) = match s {
  ~peg{ r <- { m: ('GET' / 'POST'), ' ', p: [^ ]+, (' ' c: [0-9]+ :int)? } }
    if present(c) and c >= 500 -> f"err:{m}:{p}:{c}",
  ~peg{ r <- { m: ('GET' / 'POST'), ' ', p: [^ ]+, (' ' c: [0-9]+ :int)? } }
    -> f"ok:{m}:{p}:{c ?? 0}",
  _ -> "other",
};
{
  parsed:  parse("port=8080", kv),
  subrule: parse("42", kv, { rule: "num" }),
  prefix:  parse("port=9000 extra", kv, { partial: true }),
  ok:      matches("x=7", kv),
  found:   [for m in search("noise a=1 b=22", kv) { yield m.captures }],
  routes:  [for r in ["GET /ok 200", "POST /pay 503", "GET /ping"][*] { yield route(r) }],
}
```

---

## Reference, limits, and gotchas

### Operators (highest to lowest precedence) and terminals

| Syntax | Meaning |
| --- | --- |
| `( e )` | Grouping |
| `e?`, `e*`, `e+`, `e{m}`, `e{m,}`, `e{m,n}` | Greedy quantifiers (bounds `0..=1024`) |
| `e :type` | Scalar coercion (`:int`/`:i64`, `:float`/`:f64`, `:bool`, `:date`, `:timestamp`/`:ts`, `:null`, `:str`/`:string`) |
| `&e`, `!e` | Zero-width positive/negative lookahead (`!.` matches EOF) |
| `^`, `~` | Cut operator (commits the enclosing choice) |
| `k: e`, `k = lit`, `(?<k[:type]>e)` | Object field capture / constant field (in `<-` rules) |
| `e1 e2` / `e1 / e2` | Sequence (with implicit `%skip` in `<-`) / ordered choice |
| `'lit'` / `"lit"` | String literals inside `~peg` (`''` escapes `'` inside `'...'`; `\n \r \t \0 \\ \" \' \xHH \uXXXX \u{H+}`) |
| `[class]` / `[^class]` / `.` | UTF-8 character class (ranges, `\d \D \s \S \w \W`, escapes; ASCII-only loops compile to SIMD spans) / any UTF-8 codepoint |
| `~r/pat/flags` / `/pat/flags` | Anchored regex terminal (`i` case-insensitive, `m` multiline, `s` dot-all, `u` Unicode mode) |
| `%{PAT[:name[:type]]}` | Compile-time expanded Grok pattern atom |

Comments start with `#` to end of line; `;` between rules is optional.

### Static checks and runtime budgets

- **Compile-time checks:** Every `~peg` literal compiles once with syntax and semantic diagnostics. Direct and mutual left recursion and nullable repetition loops (`e*`, `e+`, `e{m,}`) are rejected statically. Compile limits: `512` rules, `32,768` bytecode instructions, `64` nesting levels, repeat bounds `0..=1024`.
- **Runtime safety:** Execution runs on an iterative LPEG bytecode VM (no native stack overflow) with selective memoization, automatic LL(1) cuts, and SIMD-accelerated ASCII character-class spans. All operations enforce `--max-steps`, `--max-depth`, `--max-memory`, and cancellation. Compiled grammars are immutable and safe across worker threads under `--threads N`.

### Gotchas

- **Field capture `k: e` binds one term, not a sequence:** `key: [A-Za-z_][A-Za-z0-9_]*` captures only `[A-Za-z_]` (one character). Group with parentheses (`key: ([A-Za-z_][A-Za-z0-9_]*)`) or name a lexical rule (`ident := [A-Za-z_][A-Za-z0-9_]*` and `key: ident`).
- **Regex terminals with negated character classes:** Pass the `u` flag (`~r/.../u`) when using Unicode/negated character classes in regex terminals so the regex engine matches UTF-8 codepoints, or write pure PEG `("\\" . / [^"\\])*` for faster matching.
- **Explicit `:str` in mixed `@[ ... ]` choices:** When an element choice inside `@[ ... ]` mixes capturing rules (objects, arrays, `:int`/`:bool`) with plain string rules, add `:str` to the plain string rules so their matched text emits into the array.
- **Space before `:type` on rule calls:** Write `(tok :int)` or `tok :int`, not `tok:int` (which parses as field `tok` calling rule `int`).
- **Grammars containing `{` or `}`:** Use raw delimiters `~peg#{ ... }#` (or `~peg##{ ... }##` if the body contains `}#`) so a literal brace does not close the grammar prematurely.
- **CRLF files:** Match `[^\r\n]*` (not `[^\n]*`) before `_nl := "\r"? "\n"`, otherwise `[^\n]*` consumes `\r`.

### Embedding other languages inside `~peg`

Inside `--peg` (or an inline `~peg{...}`), transform captured fields inside `{ ... }` or chain post-match embeds after the rule:

```text
line <- { ip: [0-9.]+, ' ', status: [0-9]+ :int, ' ', body: .* ~jq{fromjson | .user} } ~jq{ select(.status >= 500) }
```

With `-R --peg`, a trailing `~sql{ ... }` aggregates across all matched lines (`SELECT status, COUNT(*) AS n FROM input GROUP BY status`).

---

## See also

- [Patterns and universal search](patterns-and-search.md): `match`, `matches()`, `~r/.../`, `~g/.../`, `~p{ ... }`, `search()`, `raw()`, `text()`, and `loc()`
- [Expressions, types, precedence, closures, modules, and embeds](expressions.md): `sq` syntax, precedence, and `~lang{...}` embeds
- [Structural shapes and declarative validation](shapes-and-check.md): `check { assert on ... }` rules and diagnostic reports
- [Standard library and builtin functions](builtins.md): `parse()`, `try_parse()`, `matches()`, `search()`, and `type()`
