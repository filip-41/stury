# Query values (`lib/query`)

`lib/query` holds the values and operations every query language evaluates over. jq, JSONPath, SQL, and the engine sit on top of it. It names no language: no jq builtin, flag, or message lives here, and the order it sorts in is a plain total order a frontend may wrap. It reads documents only through `tape`, never through a format's identity, takes memory only from the caller's heap, keeps no global or thread state, and walks nested input with explicit stacks.

## Values and the heap

A `Value` (`value.odin`) is 16 bytes: absent, null, false, true, an `i64`, a double, a big integer, a string, a byte string, an array, an object, a node of a document, or a handle into an overlay. Strings, big integers, and built containers live in blocks of a `Heap` (`heap.odin`) with a reference count. `retain` copies a value and `release` gives it up. A container held once is changed in place, so building an array or object by appending does not copy it.

The heap counts the bytes it hands out against `Budget.memory` and the work of long operations against the step budget. A refused allocation or an exhausted budget is a `Status`, with the failure in `h.err`, and every operation gives back what it held on the way out.

## Documents

`document_value` wraps a `tape.Document` in a `Doc_Block`. A value read out of it stays a `.Node` value (a node index and the block) until it is changed. Reading a member, an element, a key, or a number reads the tape in place (`node_read.odin`). A string with no escape is the document's bytes. A string the format decodes is decoded once into a heap block that remembers its node.

A string node with no `SPELLING_LAX` holds valid UTF-8 (the rule is stated at `tape.SPELLING_LAX`, every reader meets it, and a debug build asserts it after a whole read). So the code point count of a document string reads its lead bytes with no validation, and only text made at run time is validated first.

A document's numbers are read when they are used (`number.odin`, `number_ops.odin`). Sorting, grouping, and statistics (`sort.odin`, `group.odin`, `ordering.odin`) settle each key to a plain number once before comparing, so no comparison parses text; numeric `JSON_ORDER` sorts use an 8-bit LSD radix pass before falling back to full comparison. Built containers live in `container.odin`, and document-node accessors and cursors in `container_walk.odin`.

## Facts

`fact_read` (`facts.odin`) reads the facts a document holds on a node: tags, tag numbers, styles, comments, anchors, attributes, namespaces, element names, and text content. Facts are read from the tape whenever they are present, whatever the document's format, so a document built, converted, or deserialized with no format reads the same facts. A format that holds no fact of a kind reads null for it.

A path step `{"fact": name}` reaches a fact of the node the steps before it reach, in `getpath`, `setpath`, and `delpaths`. A comment step must be the last step, and an unknown fact name is refused with the list of facts. jq has no fact steps, so it says it cannot index with an object where the engine names the fact.

## Overlays

An overlay is an `edit.Overlay` over a document (`overlay.odin` for lifecycle, `overlay_read.odin` for reads, `overlay_mut.odin` for mutations and fact writes, `overlay_reconcile.odin` for reconciliation). An update through it records what changed and leaves every other byte to the base. `overlay_from_doc` makes one. Reading through an overlay reads the changed nodes from the overlay and the rest from the base. `fact_write` sets or removes a fact. What a format cannot spell is refused where that format writes its edits, not here. The overlay reads its base through one document index, so many updates under one container stay linear in their count.

## Paths, patches, and joins

`paths.odin` and `paths_del.odin` read, set, and delete by a path of keys and indexes. `patch.odin` and `merge_patch.odin` apply RFC 6902 JSON Patch and RFC 7396 Merge Patch to a value. They edit below a container without copying it when the container is held once, and refuse a merge patch that would need a null member. `join.odin` and `hash_index.odin` hold a hash join, whose keys keep value types apart, and an index by key into an object, whose member names are the keys' text, so `1` and `"1"` share a member there.

## Text, encoding, regex, and planning

`text.odin` and `text_ops.odin` hold code point and grapheme operations; `json_text.odin` and `json_node.odin` write values and document nodes as JSON text; `encode.odin` holds base encodings and URL escapes; `where.odin` formats source location values; `math_wasm.odin` provides freestanding wasm32 math fallbacks; `regex.odin` keeps a per-heap cache of compiled patterns over `lib/base/regex`; and `plan.odin` / `embed.odin` define the frontend-agnostic `Plan` and demand types consumed by `engine`. Language-specific stdlib helpers (libm math, Bessel functions, digests, time formatting, and text parsers like URL forms and logfmt) live in `jq/stdlib_*.odin`.
