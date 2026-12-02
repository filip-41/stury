# XML 1.0 (`xml`)

`xml` implements XML 1.0 Fifth Edition with Namespaces in XML 1.0 in UTF-8 on the shared `tape`/`hook` interface.
It parses internal DTD subsets (entity expansion, attribute defaults, and tokenized normalization) without loading
external entities, imports only layers below `lib/query`, keeps no global or thread state, builds for freestanding
`wasm32` (with `tail-call`), and guards SIMD paths behind `!kernel.NO_SIMD`.

## Document Shape & Metadata (`xml.odin`, `format.odin`, `scope.odin`, `arrays.odin`)

An XML document maps onto the `tape.Document` model as a root `.Object` containing one member for the document
element. Each element is an object member under its written tag name:

- **Leaf elements:** Empty elements emit `.Null`; text-only elements emit `.String` (or `.True`/`.False`/`.Number`
  when `Xml_Options.infer` is enabled on unescaped text).
- **Container elements:** Elements with child elements emit `.Object`, representing character runs between child
  elements as synthetic `#text` keys (`tape.SPELLING_TEXT_KEY`). Repeated sibling tag names follow `.Group` by
  default; `Xml_Options.arrays == .Always` normalizes child elements into `.Array` containers via `arrays.odin`.
- **Attributes & namespaces:** Attributes emit `tape.attribute_token` facts carrying `tape.Fact_Marks` (`ATTR_MARK_DTD`,
  `ATTR_MARK_NS`, `ATTR_MARK_ATTRIBUTE`, `ATTR_MARK_TOKENIZED` in `tape.FACT_MARKS_FORMAT`, shifted into `Token.spelling`
  by `tape.attribute`). `keep_scopes` always marks `.Namespace` present on XML documents and builds `tape.Markup_Ext`
  namespace scopes and decoded namespace URIs so `tape.namespace` and `{uri}local` expanded-name lookups resolve
  without re-walking the source.
- **Closing offsets:** `close_end` resolves container closing offsets from the last descendant or balanced tag scan
  (`balanced_end`) when an internal-subset entity was walked in place or siblings were grouped into arrays.

## Grammar Walk & Text Scanning (`walk.odin`, `states.odin`, `text.odin`, `name.odin`, `framing.odin`)

- **`walk.odin` & `states.odin`:** Tail-call state machine (`#must_tail`, `"preserve/none"` calling convention with an
  unsanitized `@(no_sanitize_address)` `call_state` entry bridge under ASan) specialized over hook type `$H` and
  `$LAX` (step budgets, entity expansion frames, and streaming pause points). Open elements stay in a stack-resident
  `WALK_LEVELS` (512) frame array before spilling to the read's allocator. Duplicate attribute checks use an inline
  `ATTR_SLOTS` linear array for small tags and spill to an open-addressed hash table for wide tags.
- **`text.odin`:** Inline short-span ASCII scans (`text_short` and `attr_short`, 16-byte SIMD or byte loops under
  `kernel.NO_SIMD`) handle short character data and attribute values before falling back to the 64-byte SIMD
  `run_span` (`span_v3`/`span_v2` on `amd64`, `span_base` elsewhere), which carries incremental UTF-8 validation and
  rejects U+FFFE/U+FFFF noncharacters. Any escape, DTD entity, or fault falls back to byte-at-a-time `exact`.
- **`name.odin` & `framing.odin`:** Table-driven XML 1.0 `NameStartChar`/`NameChar` validation (tracking colon
  presence for namespace checks) and prolog/XML-declaration/DOCTYPE/epilog framing.

## DTD, Entities, Namespaces & Decoding (`dtd.odin`, `subset.odin`, `entity.odin`, `namespaces.odin`, `decode.odin`)

- **`dtd.odin` & `subset.odin`:** Parses `<!DOCTYPE ... [...]>` internal subsets into flat `Markup_Entity` and
  `Markup_Attribute` tables indexed by a single open-addressed hash table (`Dtd_View.slots`). Pre-computes entity
  expansion bounds (`Budget.expansion`), recursion detection, and default-attribute decode flags.
- **`entity.odin` & `decode.odin`:** Expands general entities containing markup in place via `Entity_Frame` stacks
  and decodes character/entity references, CR/CRLF normalization, and tokenized attribute whitespace collapsing on
  demand through `Format.decode` (`text_decoded`) and `Format.room` (`decode_room`).
- **`namespaces.odin`:** Maintains scoped `Ns_Entry` prefix bindings and validates QNames, reserved prefixes/URIs,
  and duplicate expanded attribute names (including DTD-defaulted attributes read directly from `dtd.bytes`).

## Streaming Pieces, Parallel Build & Records (`pause.odin`, `pieces.odin`, `parallel.odin`, `records.odin`)

- **`pause.odin` & `pieces.odin`:** Frames complete markup units across sliding windows (`Units` with 64-byte SIMD
  `units_block` acceleration and exponential backoff). Consumed bytes past the internal DTD subset are released once
  entity texts (and any subset bytes needed for markup entities or defaulted `xmlns` attributes) are copied into
  `Piece` state.
- **`parallel.odin`:** Splits large documents across `Options.runner` threads at top-level child boundaries using
  speculative segment builds (`build.segment_start`/`segment_merge`) when no internal DTD subset or conflicting
  namespace/duplicate options prevent independent chunking. External-only `<!DOCTYPE ... SYSTEM>` prologs without an
  internal subset run in parallel and fall back to serial if a later segment faults so DTD diagnostics remain exact.
- **`records.odin`:** Supports `.Concatenated` (whole document) and `.Members` (direct child elements at a path) for
  `records_validate`, `records_find`, and `records_scan`, including parallel execution over `.Members` batches and
  streaming piece windows.

## Writing, Typed I/O, Edits & Schema Check (`write.odin`, `token_writer.odin`, `marshal.odin`, `unmarshal.odin`, `unmarshal_scalars.odin`, `edit.odin`, `check.odin`)

- **`write.odin` & `token_writer.odin`:** Iterative XML serializer (`Open_Frame` stack) preserving comments,
  attributes, instructions, doctypes, directives, batched start-tag and self-closing `<tag .../>` output, and raw
  validated XML spans, with SIMD and SWAR escape scanning (`!kernel.NO_SIMD` / `kernel.NO_SIMD`). `Writer` streams
  `tape.Token_Kind` events.
- **`marshal.odin`, `unmarshal.odin` & `unmarshal_scalars.odin`:** Compact typed XML serialization runs directly into
  `write.Out` through `typed.marshal_direct` with pre-encoded element tags, falling back to `Writer` for indented
  output. Iterative zero-recursion typed unmarshaling builds per-struct `Struct_Plan` field tables (linear scan for
  small structs, open-addressed hash table for wider structs) with direct scalar decoding, supporting `xml:"..."` /
  `stury:"..."` tags, child elements, attributes, `#text`/`$text` content, repeated elements, maps, pointers, unions,
  bit sets, `typed.Raw`, and `time.Time`, with OOM rollback via `Trial_Alloc`.
- **`edit.odin` & `check.odin`:** Byte-preserving markup overlay splicing (`edit.commit_markup`, `walk_fragment`
  inside `<_>...</_>`, reusing `comment_holds` and `xml.write`) and zero-DOM streaming schema checking via
  `schema_check.check_stream`.

## Key Files and Testing

- **Public entry & metadata:** `api.odin`, `xml.odin`, `format.odin`, `faults.odin`, `scope.odin`, `arrays.odin`.
- **Parser, DTD & namespaces:** `walk.odin`, `states.odin`, `text.odin`, `name.odin`, `framing.odin`, `dtd.odin`,
  `subset.odin`, `entity.odin`, `namespaces.odin`, `decode.odin`.
- **Streaming, parallel & records:** `pause.odin`, `pieces.odin`, `parallel.odin`, `records.odin`, `units_check.odin`.
- **Write, typed, edit & schema:** `write.odin`, `token_writer.odin`, `marshal.odin`, `unmarshal.odin`,
  `unmarshal_scalars.odin`, `edit.odin`, `check.odin`.
- **Tests & probes:** `xml/test/` (W3C XML conformance harness in `xml/test/conformance/`, agreement laws, pieces,
  DTD pieces, parallel, records, document, arrays, write, edit, typed, marshal, check), `xml/test/deep/`
  (100,000-level 1 MiB stack tests), `test/probes/wasm_xml/` (freestanding Wasm32 runtime probe), and
  `bench/probes/xml/`.
