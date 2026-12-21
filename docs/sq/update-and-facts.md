# Lossless Updates and Metadata Facts

`sq` treats document editing and metadata (comments, styles, XML/HTML attributes, YAML tags/anchors, spreadsheet formulas/links) as first-class features. An `update { ... }` block patches any editable format surgically without disturbing untouched bytes, while fact accessors and `with { ... }` let you read, transform, and preserve metadata cleanly.

---

## Snapshot `update { ... }` blocks

A top-level `update { ... }` program evaluates against an **immutable snapshot** of `input`, records every edit intent, validates all intents for conflicts, and commits one surgical overlay back onto the original source bytes.

- Untouched regions keep their exact formatting, comments, blank lines, indentation, key order, and number/quote spellings.
- Works across every editable stury format: JSON, JSONC, JSON5, YAML, TOML, XML, HTML, CSV/TSV, XLSX/XLSM, ODS, HCL, INI, dotenv, `.bstury`, and Markdown YAML/TOML frontmatter.

```sq
update {
  for s in input.services where s.team == 'core' {
    let next_replicas = (try_int(s.replicas) ?? 1) + 1
    set s.replicas = next_replicas
    set s.replicas.@style = 'plain'
  }
  set input.version = 2
  drop input.deprecated
  rename input.old_host -> host
  insert 'canary' before input.tags[0]
  insert region = 'eu-west' after input.env
  move input.items[2] before input.items[0]
  move input.debug after input.port
  append input.tags = 'prod'
  prepend input.tags = 'primary'
  merge input.labels = { managed_by: 'stury' }
}
```

### The 8 update verbs

| Verb | Syntax | Effect |
| --- | --- | --- |
| `set` | `set lvalue = expr` | Assign a value, fact (`.@name`), or markup attribute (`.&name`). `set x = absent` is a no-op; `set x.@comment = []` clears comments. |
| `drop` | `drop lvalue` | Delete an object member, array element, fact, or attribute. Dropping a missing target is a no-op. |
| `rename` | `rename obj.old -> new_name` | Rename an existing object member in place (`new_name` may be an identifier or string literal). |
| `insert` | `insert <val> before\|after <arr[i]>` (arrays) <br> `insert <key> = <val> before\|after <obj.k>` (objects) | Insert a new element before/after an existing array element, or insert a new `key = val` member (identifier or string key) before/after an existing object member. |
| `move` | `move <target> before\|after <anchor>` | Reorder an existing array element or object member before/after another sibling in the same container, preserving its value and attached facts. |
| `append` | `append arr_lvalue = expr` | Append an element to the end of an array. |
| `prepend` | `prepend arr_lvalue = expr` | Prepend an element to the start of an array. |
| `merge` | `merge obj_lvalue = expr` | Shallow-merge keys from an object into an object target (allowed on `input` root as well). |

### Control flow inside `update`

Use `for pat in seq [where cond] { ... }` inside `update` (arbitrarily nested). An optional header `where <cond>` right before `{` gates which items enter the loop, and composes with leading `let` and `where` clauses inside the block before the update verbs:

```sq
update {
  for s in input.services where s.enabled {
    let target = args.replicas ?? 3
    where s.replicas < target
    set s.replicas = target
  }
}
```

`yield` is not permitted inside `update` blocks, and body `where`/`let` clauses must precede verbs within each `update for` block.

### Snapshot semantics, conflicts, and root rules

- **Snapshot reads:** Every `for`, `where`, `let`, lvalue resolution, and right-hand expression reads the **original** `input`. Swapping two fields works directly without a temporary variable:
  ```sq
  update {
    set input.primary = input.secondary
    set input.secondary = input.primary
  }
  ```
- **Conflict detection:** All intents are validated before commit so partial edits never happen. Conflicts raise an error:
  - Setting the same value target twice.
  - Mutating a child inside a parent that is replaced or dropped.
  - Renaming onto an already-existing key or renaming the same key twice.
  - Dropping and inserting relative to the same removed anchor, or moving a dropped target.
  - Assigning the same fact or attribute facet twice.
  - Multiple `insert` / `append` / `prepend` operations at the same anchor are **not** conflicts — they preserve authored order.
- **Value + facet composition:** Changing a value and its own facts composes cleanly (`set s.replicas = 3; set s.replicas.@style = 'plain'`).
- **Right-hand views do not silently copy facts:** `set input.b = input.a` copies `input.a`'s semantic value only. Attach facts explicitly with `with { ... }` or `copy_facts(input.a, input.a)`.
- **Root rules and target bounds:** Replacing or dropping the root document itself (`set input = ...`, `drop input`) is refused. Root facts/attributes (`set input.@comment = 'generated'`) and root merge (`merge input = { version: 2 }`) are allowed. `update` also rejects targets outside the input document, absent `inputs` without `--slurp`, out-of-bounds negative array indices, edits inside dropped nodes (including missing children), and rename/append collisions with intermediate object prefixes.

### CLI usage (`stury edit --sq`)

Under `stury edit --sq`, explicit `update { ... }` wrappers are optional — top-level update statements (`set`, `drop`, `rename`, `insert`, `append`, `prepend`, `move`, `merge`, `for`, optionally preceded by `let`/`def`/`source`/`shape` declarations) wrap implicitly while keeping exact source `line:col` locations. Explicit `update { ... }` blocks remain valid in both `stury edit --sq` and `stury --sq`.

```sh
# Preview structural diff without modifying files (unwrapped update statements)
stury edit --sq --diff 'set input.port = 9090; insert tls = true after input.port' docs/demo/files/config.jsonc

# CI check mode (exit 1 if any file would change; supports --report json|sarif|github|gitlab|junit)
stury edit --sq --check -f migrate.sq config/

# Rewrite files atomically in place (pass --recursive for directories)
stury edit --sq -i 'set input.replicas = 3' deploy.yaml
stury edit --sq -i 'for s in input.services where s.env == "dev" { drop s }' deploy.yaml

# Framed multi-record streams (NDJSON, --seq, multi-doc YAML `---`) edit each record losslessly,
# preserving `---` separators, comments, and byte-identical untouched records (works with --diff, --check, and -i)
stury edit --sq -i 'for d in [input] where d.kind == "Deployment" { set d.spec.replicas = 3 }' manifests.yaml
stury edit --sq --diff 'for r in [input] where r.id == 2 { set r.active = true }' records.ndjson

# Pass --arg / --argjson / --with and YAML anchor options (--reflow, --edit-anchors)
stury edit --sq -i --arg env prod --reflow -f update.sq deploy.yaml
```

Relative `source` paths inside `-f /path/to/update.sq` resolve relative to `/path/to/`, while `--with` overrides resolve against the current working directory.

---

## Metadata facts and attributes

Every document view carries format metadata as typed **facts** (`.@name`) and markup **attributes** (`.&name` or `.&"name"`).

### Supported facts

| Accessor | Aliases | Shape | Writable | Formats |
| --- | --- | --- | --- | --- |
| `.@comment` | `.@comment_head`, `.@head_comment` | `string[]` (empty `[]` if none) | Yes | YAML, TOML, JSONC, JSON5, HCL, INI, dotenv, XML, HTML, XLSX/ODS, `.bstury` |
| `.@comment_inline` | `.@inline_comment` | `string[]` | Yes | YAML, TOML, JSONC, JSON5, HCL, INI, dotenv, `.bstury` |
| `.@comment_foot` | `.@foot_comment` | `string[]` | Yes | YAML, TOML, JSONC, JSON5, HCL, INI, dotenv, `.bstury` |
| `.@style` | — | `string` or `absent` | Yes | YAML, TOML, JSON5, HCL, dotenv, `.bstury` |
| `.@tag` | — | `string \| int` or `absent` | Yes | YAML (`!tag`), CBOR (tag), MessagePack (`ext`), `.bstury` |
| `.@tag_number` | — | `int` or `absent` | Yes | CBOR numeric tags, MessagePack `ext` type codes, `.bstury` |
| `.@anchor` | — | `string` or `absent` | Yes | YAML (`&name`), `.bstury` |
| `.@alias` | — | `string` or `absent` | Yes | YAML (`*name`), `.bstury` |
| `.@template_syntax` | — | `bool` or `absent` | Yes (strings only) | HCL (`${...}` templates), `.bstury` |
| `.@formula` | — | `string` or `absent` | Yes | XLSX/XLSM, ODS, `.bstury` |
| `.@link` | — | `string` or `absent` | Yes | XLSX/XLSM, ODS, `.bstury` |
| `.@attrs` | — | `[{ name, value }]` | Yes | XML, HTML, `.bstury` |
| `.&attr` / `.&"attr"` | — | `string` or `absent` | Yes | XML, HTML, `.bstury` |
| `.@name` | — | `string` or `absent` | Read-only | XML, HTML element name |
| `.@namespace` | — | `string` or `absent` | Read-only | XML namespace URI |
| `.@content` | — | mixed content array or `absent` | Read-only | XML, HTML |
| `.@pi` | — | array (`[]` if none) | Read-only | XML processing instructions |
| `.@doctype` | — | `string` or `absent` | Read-only | XML, HTML |
| `.@directives` | — | array (`[]` if none) | Read-only | YAML (`%YAML`, `%TAG`) |
| `.@merge` | — | `bool` or `absent` | Read-only | YAML (`<<` merge key) |

Valid `.@style` names include: `plain`, `single`, `double`, `literal`, `folded`, `multiline-double`, `multiline-single`, `hex`, `octal`, `binary`, `block`, `flow`, `dotted`, `implicit`.

Repeated fact kinds (`.@comment`, `.@comment_inline`, `.@comment_foot`, `.@pi`, `.@directives`, `.@attrs`) always return an array (empty `[]` when missing); scalar facts and `.&attr` return their value or `absent` when missing.

### Dynamic inspection and helpers

- **`facts(v)`:** Returns an array of `{ kind, name?, value }` records for every fact and attribute attached to `v`.
- **`fact(v, name)`:** Reads fact `name` dynamically (an optional leading `@` is stripped, so `fact(x, 'comment')` and `fact(x, '@comment')` are identical).
- **`attr(v, name)`:** Reads markup attribute `name` dynamically.
- **`copy_facts(value, from)`:** Copies all writable facts and attributes from `from` onto `value`, returning a new annotated value.
- **`plain(v)`:** Strips view provenance and all attached facts/attributes recursively, returning a pure semantic value (`absent` stays `absent`).

### Functional annotation with `with { ... }`

Outside `update` blocks, attach or override facts non-destructively using `expr with { @fact: value, &attr: value }`:

```sq
# Annotate synthesized values for YAML or XML output
{
  host: 'api.example' with { @comment_inline: 'primary endpoint', @style: 'single' },
  port: 8080 with { @comment: ['listening port'] },
  item: 'widget' with { &sku: 'A1', &active: 'true' },
}
```

- `with { ... }` is left-associative, below `??` and arithmetic and above comparisons, so annotations attach cleanly before comparisons (`1 + 2 with { @comment: 'sum' } == 3`, `trim(input.name) with { @comment: 'a' } == 'hi'`).
- An entry whose value is `absent` is skipped.
- For repeated facts (like `@comment`), a single string sets one item, a non-empty array sets items in order, and `[]` clears that fact kind.
- `absent with { ... }` evaluates entry expressions for errors and remains `absent`.

---

## Cross-format fact portability

Because stury stores facts in a shared format-independent model, facts survive across formats that share a capability and round-trip losslessly through `.bstury`:

- **Comments** (`@comment`, `@comment_inline`, `@comment_foot`) transfer cleanly between YAML, TOML, JSONC, JSON5, HCL, INI, dotenv, XML/HTML, spreadsheets, and `.bstury`.
- **Styles** (`@style`) transfer where the target syntax supports them (e.g. single/double quotes and hex integers between YAML, TOML, and JSON5; unsupported styles fall back safely to canonical formatting).
- **Markup attributes** (`&attr`) transfer between XML, HTML, and `.bstury`. When converting to JSON, pass `--with-attrs` to materialize `@attr` keys, or project them explicitly in `sq`; otherwise stury prints a dropped-attributes note on stderr.
- **Spreadsheet facts** (`@formula`, `@link`) round-trip between XLSX, ODS, and `.bstury`.
- **YAML/CBOR tags and anchors** (`@tag`, `@tag_number`, `@anchor`, `@alias`) round-trip within their supporting formats and `.bstury`.
- When converting to a format that cannot represent certain facts (such as plain JSON), those facts drop cleanly; pass `--facts` on `stury fmt` or `stury diff` to inspect dropped or changed facts explicitly.
