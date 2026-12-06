# XML 1.0 (`xml`)

`xml` implements XML 1.0 Fifth Edition with Namespaces in XML 1.0 in UTF-8 on the shared `tape`/`hook` interface. It parses internal DTD subsets (entity expansion, attribute defaults, and tokenized normalization) without loading external entities, imports only layers below `lib/query`, holds no mutable global or thread state, builds freestanding on `wasm32` (with `tail-call`), and guards SIMD paths behind `!kernel.NO_SIMD`.

## Document Shape and Metadata (`xml.odin`, `format.odin`, `scope.odin`, `arrays.odin`)

An XML document maps onto `tape.Document` as a root `.Object` containing one member for the document element. Each element is an object member under its written tag name:

- **Leaf elements:** Empty elements emit `.Null`; text-only elements emit `.String` (or `.True`, `.False`, `.Number` when `Xml_Options.infer` is enabled on unescaped text).
- **Container elements:** Elements with child elements emit `.Object`, representing character runs between child elements as synthetic `#text` keys (`tape.SPELLING_TEXT_KEY`). Repeated sibling tag names follow `.Group` by default; `Xml_Options.arrays == .Always` normalizes child elements into `.Array` containers via `arrays.odin`.
- **Attributes and namespaces:** Attributes emit `tape.attribute_token` facts carrying `tape.Fact_Marks` (`ATTR_MARK_DTD`, `ATTR_MARK_NS`, `ATTR_MARK_ATTRIBUTE`, `ATTR_MARK_TOKENIZED` in `tape.FACT_MARKS_FORMAT`, shifted into `Token.spelling` by `tape.attribute`). `keep_scopes` marks `.Namespace` present on XML documents and builds `tape.Markup_Ext` namespace scopes and decoded namespace URIs so `tape.namespace` and `{uri}local` expanded-name lookups resolve without re-walking the source.
- **Closing offsets:** `close_end` resolves container closing offsets from the last descendant or balanced tag scan (`balanced_end`) when an internal-subset entity was walked in place or siblings were grouped into arrays.

## Grammar Walk and Text Scanning

Files: `walk.odin`, `states.odin`, `states_content.odin`, `emit.odin`, `text.odin`, `name.odin`, `framing.odin`, `doctype.odin`.

- **`walk.odin`, `states.odin`, `states_content.odin`, `emit.odin`:** Tail-call state machine (`#must_tail`, `"preserve/none"` calling convention with an unsanitized `@(no_sanitize_address)` `call_state` entry bridge under ASan) specialized over hook type `$H` and `$LAX` (step budgets, entity expansion frames, and streaming pause points). Open elements stay in a stack-resident `WALK_LEVELS` (512) frame array before spilling to the read's allocator. Duplicate attribute checks use an inline `ATTR_SLOTS` linear array for small tags and spill to an open-addressed hash table for wide tags.
- **`text.odin`:** Inline short-span ASCII scans (`text_short` and `attr_short`, 16-byte SIMD or byte loops under `kernel.NO_SIMD`) handle short character data and attribute values before falling back to 64-byte SIMD `run_span` (`span_v3`/`span_v2` on `amd64`, `span_base` elsewhere), which carries incremental UTF-8 validation and rejects U+FFFE/U+FFFF noncharacters. Any escape, DTD entity, or fault falls back to byte-at-a-time `exact`.
- **`name.odin`, `framing.odin`, `doctype.odin`:** Table-driven XML 1.0 `NameStartChar`/`NameChar` validation (tracking colon presence for namespace checks) and prolog, XML declaration, DOCTYPE, and epilog framing.

## DTD, Entities, Namespaces, and Decoding

Files: `dtd.odin`, `subset.odin`, `subset_decls.odin`, `entity.odin`, `entity_walk.odin`, `namespaces.odin`, `decode.odin`.

- **`dtd.odin`, `subset.odin`, `subset_decls.odin`:** Parses `<!DOCTYPE ... [...]>` internal subsets into flat `Markup_Entity` and `Markup_Attribute` tables indexed by one open-addressed hash table (`Dtd_View.slots`). Pre-computes entity expansion bounds (`Budget.expansion`), recursion detection, and default-attribute decode flags.
- **`entity.odin`, `entity_walk.odin`, `decode.odin`:** Expands general entities containing markup in place via `Entity_Frame` stacks and decodes character and entity references, CR/CRLF normalization, and tokenized attribute whitespace collapsing on demand through `Format.decode` (`text_decoded`) and `Format.room` (`decode_room`).
- **`namespaces.odin`:** Maintains scoped `Ns_Entry` prefix bindings and checks QNames, reserved prefixes and URIs, and duplicate expanded attribute names (including DTD-defaulted attributes read directly from `dtd.bytes`).

## Streaming Pieces, Parallel Build, and Records (`pause.odin`, `pieces.odin`, `parallel.odin`, `records.odin`)

- **`pause.odin` and `pieces.odin`:** Frames complete markup units across sliding windows (`Units` with 64-byte SIMD `units_block` scanning and exponential backoff). Consumed bytes past the internal DTD subset are released once entity texts (and any subset bytes needed for markup entities or defaulted `xmlns` attributes) are copied into `Piece` state.
- **`parallel.odin`:** Splits large documents across `Options.runner` threads at top-level child boundaries using speculative segment builds (`build.segment_start`/`segment_merge`) when no internal DTD subset or conflicting namespace/duplicate options prevent independent chunking. External-only `<!DOCTYPE ... SYSTEM>` prologs without an internal subset run in parallel and fall back to serial if a later segment faults so DTD diagnostics match serial runs.
- **`records.odin`:** Supports `.Concatenated` (whole document) and `.Members` (direct child elements at a path) for `records_validate`, `records_find`, and `records_scan`, including parallel execution over `.Members` batches and streaming piece windows.

## Writing, Typed I/O, Edits, Schema Check, and Models

Files: `write.odin`, `write_escaped.odin`, `write_misc.odin`, `write_text.odin`, `marshal.odin`, `marshal_direct.odin`, `edit.odin`, `model.odin`, plus shared markup helpers in `lib/codec/markup/`.

- **`write.odin`, `write_escaped.odin`, `write_misc.odin`, `write_text.odin`:** Iterative XML serializer (`Open_Frame` stack) preserving comments, attributes, instructions, doctypes, directives, batched start-tag and self-closing `<tag .../>` output, and raw validated XML spans, with SIMD and SWAR escape scanning (`!kernel.NO_SIMD` / `kernel.NO_SIMD`). `Writer` (in `write.odin`) streams `tape.Token_Kind` events.
- **`marshal.odin` and `marshal_direct.odin`:** Compact typed XML serialization runs directly into `write.Out` through `typed.marshal_direct` with pre-encoded element tags, falling back to `Writer` for indented output. Typed unmarshaling delegates to the shared iterative markup unmarshaler in `lib/codec/markup/` (`unmarshal.odin`, `unmarshal_plan.odin`, `unmarshal_containers.odin`, `unmarshal_scalars.odin`), supporting `xml:"..."` / `stury:"..."` tags, child elements, attributes, `#text`/`$text` content, repeated elements, maps, pointers, unions, bit sets, `typed.Raw`, and `time.Time`, with OOM rollback via `Trial_Alloc`.
- **`edit.odin` and `model.odin`:** Byte-preserving markup overlay splicing delegates to `lib/codec/markup/compose.odin` (`walk_fragment` inside `<_>...</_>`, reusing `comment_holds` and `xml.write`). `check`, `load`, and `dump` (`model.odin`) stream directly without an intermediate `tape.Document`.

## Key Files and Testing

- **Public entry and metadata:** `api.odin`, `xml.odin`, `format.odin`, `faults.odin`, `scope.odin`, `arrays.odin`.
- **Parser, DTD, and namespaces:** `walk.odin`, `states.odin`, `states_content.odin`, `emit.odin`, `text.odin`, `name.odin`, `framing.odin`, `doctype.odin`, `dtd.odin`, `subset.odin`, `subset_decls.odin`, `entity.odin`, `entity_walk.odin`, `namespaces.odin`, `decode.odin`.
- **Streaming, parallel, and records:** `pause.odin`, `pieces.odin`, `parallel.odin`, `records.odin`.
- **Write, typed, edit, schema, model:** `write.odin`, `write_escaped.odin`, `write_misc.odin`, `write_text.odin`, `marshal.odin`, `marshal_direct.odin`, `edit.odin`, `model.odin`, plus `lib/codec/markup/`.
- **Tests and probes:** `xml/test/` (W3C XML conformance harness in `xml/test/conformance/`, agreement laws, pieces, DTD pieces, parallel, records, document, arrays, write, edit, typed, marshal, check), `xml/test/deep/` (100,000-level 1 MiB stack tests), `test/probes/wasm_xml/` (freestanding Wasm32 runtime probe), and `bench/probes/xml/`.
