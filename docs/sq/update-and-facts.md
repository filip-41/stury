# Lossless document updates (`update` / `doc update`) and semantic facts

`sq` supports lossless, snapshot-based editing across all 13 CST-backed text and config formats (`json`, `jsonc`, `json5`, `yaml`, `xml`, `html`, `toml`, `hcl`, `ini`, `dotenv`, `properties`, `lua`, `textproto`), plus in-memory `doc update { ... }` expressions inside regular queries. Comments, key order, quote styles, indentation, CRLF line endings, UTF-8 BOM, and UTF-16 encodings stay intact on every untouched part of the file.

For CLI workflows (including `stury edit --diff`, `--check`, `-i`, and `.xlsx`/`.ods` editing), see the [Lossless editing guide](../guides/lossless-editing.md).

## Top-level `update { ... }` vs `doc update { ... }`

- **Top-level `update { ... }`:** Edits `input` losslessly and outputs the modified source text. Under `stury edit --sq`, bare update statements (`set`, `insert`, `drop`, `rename`, etc.) wrap automatically into an `update { ... }` block. Simple single-key updates on JSON and HCL take a fast direct-splice path.
- **Expression `doc update { ... }`:** Applies an update block to any value `doc` inside a query and returns the modified value without touching disk.

## Snapshot semantics and conflict checks

Every right-hand expression inside an `update { ... }` block reads from an immutable snapshot of the input document before any changes apply. Before writing anything, `sq` checks the collected edits in three passes:

1. Checks per-target conflicts (assigning or dropping the same path twice, replacing or dropping the root document with `set`/`drop`, or inserting duplicate keys).
2. Checks cross-statement conflicts (editing inside a subtree that another statement drops or replaces, or conflicting renames/moves on the same sibling).
3. Orders the validated edits deterministically and commits them atomically. If any conflict is found, no bytes are changed.

`let` and `where` statements inside an `update` block must come before update verbs. `yield` is not allowed inside `update { ... }`.

## Update verbs

| Verb | Syntax | Behavior |
| --- | --- | --- |
| `set` | `set target = expr` | Sets the value (or `.@fact` / `.&attr`) at `target`, creating missing parent objects as needed. Errors if `expr` evaluates to `absent`. |
| `set?` | `set? target = expr` | Same as `set`, but skips the edit when `expr` evaluates to `absent`. |
| `drop` | `drop target` | Deletes an object member, array element, `.@fact`, or `.&attr` (ignores missing targets). |
| `rename` | `rename target -> new_key` | Renames an object key while keeping its value and surrounding comments. |
| `insert` (object) | `insert key = expr before\|after anchor` | Inserts a new object member immediately before or after sibling `anchor`. |
| `insert` (array) | `insert expr before\|after anchor` | Inserts a new array element immediately before or after sibling `anchor`. |
| `move` | `move target before\|after anchor` | Moves sibling `target` before or after sibling `anchor` in the same container. |
| `append` | `append target = expr` | Appends `expr` to the end of the array at `target`. |
| `prepend` | `prepend target = expr` | Prepends `expr` to the start of the array at `target`. |
| `merge` | `merge target = obj_expr` | Shallow-merges entries of `obj_expr` into the object at `target` (root allowed). |
| `for` | `for pat in source [where cond] { ... }` | Runs nested update verbs over matching elements. |

### Example

```sq
update {
  let next_port = input.server.port + 1
  where input.env == "staging"

  set input.server.port = next_port
  set? input.server.host = args?.host
  rename input.server.old_name -> service_name
  insert tls = true after input.server.port
  append input.server.hosts = "edge-3.internal"
  merge input.labels = { managed_by: "stury", tier: "web" }
  drop input.server.deprecated

  for item in input.pools where item.weight == 0 {
    drop item
  }
}
```

## Semantic facts (`.@`) and markup attributes (`.&`)

Format-native metadata (comments, YAML tags/anchors/styles, XML attributes/namespaces/PI/CDATA, CBOR tags, MessagePack extensions, HCL templates) is tracked separately from data values so plain queries stay clean:

- **Read facts and attributes:** `node.@comment`, `node.@tag`, `node.@style`, `fact(node, "comment")`, `facts(node)`, and for XML/HTML attributes `elem.&id`, `elem.&href`, or `attr(elem, "href")`.
- **Attach facts in expressions:** `value with { @comment: "generated", &id: "item-1" }` or `copy_facts(dst, src)`.
- **Edit facts in `update { ... }`:**
  - `set input.port.@comment = "HTTPS listener"`
  - `set input.link.&rel = "noopener"`
  - `drop input.link.&target`
- **Value equality (`==` / `!=`) vs fact-sensitive equality (`same`):** `a == b` and `a != b` compare data values only and skip loading format facts. `a same b` compares both values and attached facts.
