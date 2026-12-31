# Lossless config, markup, and spreadsheet editing

Editing a config file through a normal parser and serializer usually creates noisy diffs. Comments vanish, string quotes flip, indentation shifts, and keys get reordered. `stury edit` and `stury patch` avoid that by parsing the file into a span-indexed syntax tree and rewriting only the bytes you changed. Everything else stays byte-for-byte identical, including comments, whitespace, key order, line endings, and original UTF-8 BOM or UTF-16 encodings.

Here is a quick example using [`playground/files/deploy.yaml`](../../playground/files/deploy.yaml):

```yaml
# web servers
replicas: 3 # scaled by hand
image: web:1.4
ports: [80, 443]
```

Bump `replicas` from `3` to `5`:

```sh
stury edit '.replicas = 5' playground/files/deploy.yaml
```

```yaml
# web servers
replicas: 5 # scaled by hand
image: web:1.4
ports: [80, 443]
```

Both the header comment and the inline comment on `replicas` remain untouched, and `ports` keeps its inline bracket layout.

## Supported formats

Lossless syntax-tree editing works on text, config, and markup formats:

| Category | Formats |
| --- | --- |
| JSON family | `json`, `jsonc`, `json5` |
| Config files | `yaml`, `toml`, `hcl`, `ini`, `dotenv`, `properties`, `lua`, `textproto` |
| Markup | `xml`, `html`, `markdown` |

In addition, `stury edit` and `stury patch` support direct writeback on Excel (`.xlsx`, `.xlsm`) and OpenDocument (`.ods`) spreadsheets, keeping untouched sheets, styles, and formulas intact.

## Quick edits with dot paths

By default, `stury edit` accepts a compact `jq`-style edit grammar for setting, inserting, deleting, and renaming values. You can chain multiple operations in one command with `|`.

| Operation | Syntax | What it does |
| --- | --- | --- |
| Set value | `.a.b = <json>` | Replaces an existing key or array slot with a JSON value |
| Quoted key | `."a.b" = <json>` | Targets a key containing dots, spaces, or special characters |
| Negative index | `.items[-1] = <json>` | Indexes from the end of an array (`-1` is the last element) |
| Add entry | `add(.a.b; <json>)` | Inserts at an array index or sets a key on an object |
| Delete | `del(.a.b)` | Removes an object key or array element |
| Rename key | `rename(.a.b; "new")` | Renames a key while keeping its value and comments |

Here is a chained edit on `playground/files/deploy.yaml`:

```sh
stury edit '.replicas = 5 | .ports[-1] = 8443 | rename(.image; "container")' \
  playground/files/deploy.yaml
```

```yaml
# web servers
replicas: 5 # scaled by hand
container: web:1.4
ports: [80, 8443]
```

By default, assigning to a missing key fails with a suggestion (`did you mean ...?`) so typos do not silently create stray config keys. Pass `--create` (or its alias `--upsert`) when you want `stury edit` to create missing parent or leaf keys:

```sh
stury edit --create \
  '.port = 9090 | ."tls.enabled" = true | add(.hosts[1]; "mid")' \
  playground/files/config.jsonc
```

```jsonc
{
  // the port the server listens on
  "port": 9090,
  "hosts": ["a", "mid", "b"],
  "tls.enabled": true
}
```

### Editing XML and HTML paths

On XML and HTML files, edit paths start with the top-level element tag. If you omit the root tag on XML or HTML, `stury` prints a hint showing the expected prefix.

```sh
stury edit '.order.item[1] = 5' playground/files/order.xml
```

```xml
<order id="42">
  <item sku="A1">3</item>
  <item sku="B2">5</item>
</order>
```

On HTML files, you can edit element text, remove repeated elements by index, and update or remove attributes with `"@attr"` steps (pass `--create` to add a new attribute):

```sh
stury edit '.title = "Daily News" | .ul.li[0].a."@href" = "/featured" | del(.ul.li[2])' \
  playground/files/page.html
```

```html
<!doctype html>
<title>Daily News</title>
<ul>
  <li><a class="story" href="/featured">First</a>
  <li><a class="story" href="/b">Second</a>
  </ul>
```

For streaming CSS-selector rewrites over large HTML5 files without loading the whole document into memory, see [Querying and rewriting HTML and XML](html-and-xml.md).

## Multi-step edits with `sq`

When an edit needs computed values, conditional loops, key ordering, or comment updates, reach for `sq` update scripts.

`stury edit` detects the edit language automatically:

1. Passing `--sq` or `--jq` forces that grammar explicitly.
2. Passing `-f script.sq` picks `sq` based on the `.sq` file extension.
3. Otherwise, an inline expression whose trimmed text starts with `.`, `[`, `del(`, `add(`, or `rename(` runs in dot-path / JSON Patch mode. Anything else (such as `set ...`, `insert ...`, `drop ...`, or `update { ... }`) runs as an `sq` update script.

That means a one-liner like `stury edit 'set input.server.port = 9090' server.toml` works without even passing `--sq`.

Inside an `sq` update script, statements are separated by newlines or `;`. Every right-hand expression evaluates against the original snapshot of the document, and `stury` checks for conflicting writes (such as modifying a child of a dropped subtree) before touching a single byte.

| Verb | Syntax | What it does |
| --- | --- | --- |
| `set` | `set target = expr` | Replaces a value, creating missing intermediate objects; errors if `expr` is `absent` |
| `set?` | `set? target = expr` | Like `set`, but skips the edit when `expr` is `absent` (useful with optional `--arg` values) |
| `insert` | `insert key = expr before\|after anchor` | Inserts an object key or array item immediately before or after a sibling |
| `move` | `move target before\|after anchor` | Reorders a sibling inside the same container |
| `append` | `append target = expr` | Appends an item to the end of an array |
| `prepend` | `prepend target = expr` | Prepends an item to the start of an array |
| `merge` | `merge target = obj_expr` | Shallow-merges keys into an object |
| `rename` | `rename target -> new_key` | Renames an existing key |
| `drop` | `drop target` | Deletes a key, array item, comment, or attribute (skips if missing) |
| `for` | `for x in seq [where cond] { ... }` | Applies nested updates across matching items |

Here is a multi-step update against a YAML service config (`app.yaml`):

```yaml
# Service configuration
service: api
server:
  host: 127.0.0.1 # loopback only
  port: 8080
  deprecated: true
pools:
  - name: primary
    weight: 10
  - name: canary
    weight: 0
labels:
  env: staging
```

Run the update script, binding an optional CLI argument with `--arg`:

```sh
stury edit --sq '
  let next_port = input.server.port + 100
  set input.server.port = next_port
  set? input.server.host = args?.host
  set? input.server.region = args?.region
  set input.server.port.@comment = "HTTPS listener"
  insert tls = true after input.server.port
  rename input.service -> app_name
  append input.pools = { name: "backup", weight: 5 }
  prepend input.pools = { name: "edge", weight: 20 }
  merge input.labels = { managed_by: "stury" }
  drop input.server.deprecated
  for p in input.pools where p.weight == 0 {
    drop p
  }
' --arg host "0.0.0.0" app.yaml
```

```yaml
# Service configuration
app_name: api
server:
  host: 0.0.0.0 # loopback only
  # HTTPS listener
  port: 8180
  tls: true
pools:
  -
    name: edge
    weight: 20
  - name: primary
    weight: 10
  -
    name: backup
    weight: 5
labels:
  env: staging
  managed_by: stury
```

Notice that `set? input.server.region = args?.region` was skipped cleanly because `--arg region` was not passed, while `host` updated to `0.0.0.0` without losing its `# loopback only` comment.

You can also reorder sections with `move`:

```sh
stury edit --sq 'move input.labels before input.server' app.yaml
```

### Editing comments and XML attributes

In `sq` update scripts, comment metadata is addressed with `.@` and XML attributes with `.&`:

- `.@comment` sets or drops the leading comment above a key or item.
- `.@comment_inline` updates the inline trailing comment on the same line.
- `.@comment_foot` targets a container's footer comment.
- `.&attr` sets or drops an XML attribute on an element.

```sh
# Replace an inline comment in YAML
stury edit --sq 'set input.replicas.@comment_inline = "managed by CI"' \
  playground/files/deploy.yaml
```

```yaml
# web servers
replicas: 3 # managed by CI
image: web:1.4
ports: [80, 443]
```

```sh
# Update one XML attribute and remove another
stury edit --sq 'set input.order.&id = "99"; drop input.order.item[1].&sku' \
  playground/files/order.xml
```

```xml
<order id="99">
  <item sku="A1">3</item>
  <item>zero</item>
</order>
```

Plain JSON does not support comments, so setting `.@comment` on a `.json` file returns an error (use `--from jsonc` or `--from json5` if the file allows comments). In `sq`, `.&attr` applies to XML; for HTML attributes, use dot-path `."@attr"` in `stury edit` or `stury rewrite --html`.

## Safe editing workflow

When scripting edits across a repository, preview and verify before writing changes back to disk.

1. Preview with `--diff`. This prints a unified diff without modifying any file, exiting `1` if changes would happen and `0` if the file already matches.

```sh
stury edit --diff --verify '.replicas = 5' playground/files/deploy.yaml
```

```diff
--- playground/files/deploy.yaml
+++ playground/files/deploy.yaml
@@ -1,4 +1,4 @@
 # web servers
-replicas: 3 # scaled by hand
+replicas: 5 # scaled by hand
 image: web:1.4
 ports: [80, 443]
```

2. Add `--verify` to re-parse and verify the rewritten document before output is written.
3. For multi-file edits that must satisfy a schema or query invariant before any file changes on disk, pass `--atomic` (implies `-i`) with `--verify-schema` and/or `--verify-query`:

```sh
stury edit --atomic --verify-schema deploy.schema.json \
  --verify-query '.replicas >= 2' --verify-lang jq \
  '.replicas = 3' deploy/*.yaml
```

If any staged file fails syntax, CST, schema, or query verification, none of the target files are replaced.

4. Write atomically with `-i` (`--in-place`), which writes to a temporary file in the same directory and renames it into place. Note three guardrails on `-i`:
   - It refuses stdin (`-`).
   - It refuses compressed files (`.gz`, `.zst`, `.lz4`, `.bz2`, `.xz`); write to `-o FILE` instead.
   - On directories, it requires `-r` / `--recursive` (`stury edit -i -r '.replicas = 5' deploy/`).
5. Enforce clean files in CI with `--check`. It exits `0` when no file would change and `1` (printing `would modify: <file>`) when any file is out of sync. Combine `--check` with `--report sarif`, `github`, `gitlab`, `json`, or `junit` for CI annotations.

```sh
stury edit --check '.replicas = 5' playground/files/deploy.yaml
```

### Handling YAML anchors and aliases (`--edit-anchors`)

Suppose a YAML file shares defaults across services using `&anchor` and `*alias`:

```yaml
defaults: &def
  timeout: 30
  retries: 3
api:
  <<: *def
  port: 8080
worker: *def
```

If you try to change `.worker.timeout = 60`, `stury` refuses by default (exit `5`) because changing `worker` requires breaking the `*def` alias:

```sh
stury edit '.worker.timeout = 60' anchors.yaml
# stury: anchors.yaml: edit would unshare a YAML alias/anchor
```

Pass `--edit-anchors` when you intentionally want to unshare that alias into its own mapping while leaving `defaults` and `api` intact:

```sh
stury edit --edit-anchors '.worker.timeout = 60' anchors.yaml
```

```yaml
defaults: &def
  timeout: 30
  retries: 3
api:
  <<: *def
  port: 8080
worker:
  timeout: 60
  retries: 3
```

## Applying and generating patches

`stury` supports both standard JSON patch formats and applies them through the same lossless editor, so you can generate a patch from two documents and apply it to a commented YAML, TOML, or JSONC file without losing formatting.

### RFC 6902 JSON Patch

Generate an RFC 6902 patch array with `stury diff --emit-patch`:

```sh
stury diff --emit-patch playground/files/old.json playground/files/new.json > changes.patch.json
cat changes.patch.json
```

```json
[{"op":"replace","path":"/port","value":9090},{"op":"replace","path":"/replicas","value":"3"},{"op":"add","path":"/tags/1","value":"y"},{"op":"remove","path":"/debug"}]
```

Apply the patch file with `stury patch` (you can pass the file path directly, use `-f changes.patch.json`, or pass an inline JSON array starting with `[`):

```sh
stury patch changes.patch.json playground/files/old.json
```

```json
{"port": 9090, "replicas": "3", "tags": ["x", "y"]}
```

`stury patch` accepts the same safety flags as `stury edit`: `--diff`, `--check`, `--verify`, `-i`, `-o`, and `--edit-anchors`.

### RFC 7396 JSON Merge Patch

When you prefer a partial object overlay (where `null` deletes a key), emit an RFC 7396 Merge Patch with `stury diff --emit-merge-patch` and apply it from a file with `--merge-patch`:

```sh
stury diff --emit-merge-patch playground/files/old.json playground/files/new.json > merge.json
cat merge.json
```

```json
{"debug":null,"port":9090,"replicas":"3","tags":["x","y"]}
```

```sh
stury edit --merge-patch merge.json playground/files/old.json
```

```json
{"port": 9090, "replicas": "3", "tags": ["x", "y"]}
```

`--merge-patch` expects a path to a JSON file (it works with both `stury edit` and `stury patch`).

### Editing Textproto configs

Protocol Buffers TextFormat (`.textproto`, `.txtpb`, `.pbtxt`) uses the same span-indexed CST editor, preserving `#` comments, `{}` vs `<>` message delimiters, field ordering, and adjacent string literals:

```sh
stury edit '.server.port = 9090' service.textproto
```

To decode or encode binary protobuf wire files (`.pb`, `.binpb`), pass `--proto FILE --proto-message NAME`. Without `--proto`, binary wire decoding falls back to numeric string field keys (`"1"`, `"2"`, ...) and serializes `bytes` as base64.

## Editing Excel and OpenDocument spreadsheets

`stury edit` updates `.xlsx`, `.xlsm`, and `.ods` workbooks directly from the command line using A1 cell references. It rewrites only the touched worksheet XML and shared strings inside the archive while keeping untouched sheets, cell styles, and formulas intact. Dependent cached formula values are recalculated automatically, and on Excel workbooks (`.xlsx`/`.xlsm`), stale `xl/calcChain.xml` entries and their relationship references are removed so Excel recalculates cleanly on open.

### Cell path syntax

- `.A1 = 42` edits cell `A1` on the first worksheet (or the worksheet chosen with `--sheet NAME_OR_INDEX`).
- `.Sheet2.B2 = "=SUM(A1:A5)"` targets a named sheet directly (sheet matching is case-insensitive). You can also index sheets by 0-based position, such as `.[1].B2 = 10`.
- Strings starting with `=` are written as formulas; plain numbers, strings, and booleans are written as cell values.
- Clear a cell with either `del(.B2)` or `.B2 = null`.

Suppose `sales.xlsx` starts with three columns (`item`, `qty`, `price`) and two data rows. Add a `total` column with formulas and preview the result with `--diff`:

```sh
stury edit --diff \
  '.D1 = "total" | .D2 = "=B2*C2" | .D3 = "=B3*C3" | .D4 = "=SUM(D2:D3)"' \
  sales.xlsx
```

```diff
--- sales.xlsx
+++ sales.xlsx
@@ -1,9 +1,13 @@
 Sheet1!A1 = Str("item")
 Sheet1!B1 = Str("qty")
 Sheet1!C1 = Str("price")
-Sheet1!A2 = Str("apple")
-Sheet1!B2 = Int(2)
-Sheet1!C2 = Int(3)
-Sheet1!A3 = Str("banana")
-Sheet1!B3 = Int(4)
-Sheet1!C3 = Int(5)
+Sheet1!D1 = Str("total")
+Sheet1!A2 = Str("apple")
+Sheet1!B2 = Int(2)
+Sheet1!C2 = Int(3)
+Sheet1!D2 = =B2*C2 (cached: Int(6))
+Sheet1!A3 = Str("banana")
+Sheet1!B3 = Int(4)
+Sheet1!C3 = Int(5)
+Sheet1!D3 = =B3*C3 (cached: Int(20))
+Sheet1!D4 = =SUM(D2:D3) (cached: Int(26))
```

Write the updated workbook with `-o`, then change `B2` in place with `-i`:

```sh
stury edit '.D1 = "total" | .D2 = "=B2*C2" | .D3 = "=B3*C3" | .D4 = "=SUM(D2:D3)"' \
  sales.xlsx -o sales_calc.xlsx

stury edit -i '.Sheet1.B2 = 10' sales_calc.xlsx
stury '.' --table sales_calc.xlsx
```

```text
┌────────┬──────┬───────┬───────┐
│ item   │ qty  │ price │ total │
├────────┼──────┼───────┼───────┤
│ apple  │   10 │     3 │    30 │
│ banana │    4 │     5 │    20 │
│ null   │ null │ null  │    50 │
└────────┴──────┴───────┴───────┘
(3 rows)
```

Notice that `D2` updated from `6` to `30` and `D4` updated from `26` to `50` while keeping the original `=B2*C2` and `=SUM(D2:D3)` formulas intact.

### Flags and limits on spreadsheet edits

- `--diff`, `--check`, `-o FILE`, `-i` / `--in-place`, and `--sheet` all work on `.xlsx`, `.xlsm`, and `.ods` files.
- Writing raw binary workbook bytes directly to an interactive terminal is blocked unless you redirect stdout, pass `-o` or `-i`, or explicitly pass `--force`.
- `stury patch` also works on spreadsheets with `add`, `replace`, and `remove` operations using `/SheetName/A1` JSON Pointers (for example, `[{"op":"replace","path":"/Sheet1/B2","value":7}]`).
- `rename()` and `--merge-patch` are not supported on spreadsheets.

## See also

- [3-way structural merging and Git merge driver](merge.md)
- [Querying and rewriting HTML and XML](html-and-xml.md)
- [`sq` update blocks and semantic facts](../sq/update-and-facts.md)
- [CLI reference](../cli.md)
