package edit

import "base:runtime"
import "core:strings"
import "stury:lib/core/tape"

// Errors, refusal groups, commit options, and splice descriptors for `lib/ops/edit`.
//
// Refusals fall into three groups:
// 1. `Format_Impossible`: impossible in the target format; always refused, even under `Options.reflow = true`.
// 2. `Layout_Conflict`: layout the local splicer cannot preserve byte-locally; accepted by default wherever the
//    composers can express it (multi-range members, TOML sections before top-level lines, comments in multi-item
//    flow lines, neighbour style inheritance); any remaining case is refused unless `Options.reflow` is enabled,
//    in which case the smallest enclosing container is rewritten and reported in `Commit_Result.rewritten`.
// 3. `Alias_Unshare`: edits through YAML aliases, live-aliased anchors, or merge keys; runs under `Options.reflow = true`
//    (unsharing the edited path) or, for anchor definition edits, `Options.edit_anchors = true` (updating aliases too).

Refusal_Group :: enum u8 {
	Format_Impossible,
	Layout_Conflict,
	Alias_Unshare,
	Formula_Protected,
}

Refusal_Kind :: enum u8 {
	None,
	// Group 1: Format_Impossible (never bypassed by `Options.reflow`).
	No_Document,
	Partial_Document,
	Bad_Handle,
	Bad_Path,
	Wrong_Container,
	Bad_Position,
	Bad_Order,
	Bad_Xml_Comment,
	Bad_Name,
	Void_Content,
	Root_Shape,
	Empty_Markup_Array,
	Nested_Markup_Array,
	Text_Markup,
	Fact_No_Place,
	Unspellable_Value,
	Invalid_Result,
	Unsupported,
	// Group 2: Layout_Conflict (accepted under `Options.reflow = true`).
	Layout_Reflow_Needed,
	// Group 3: Alias_Unshare (accepted under `Options.reflow = true`, or `Options.edit_anchors = true` for anchor definitions).
	Alias_Edit_Requires_Reflow,
	// Group 4: Formula_Protected (accepted under `Options.overwrite_formulas = true`).
	Formula_Cell,
}

// Structured edit refusal with its detail message, optional source byte offset, optional base node, kind, and group.
Refusal :: struct {
	detail: string,
	at:     u64,
	node:   tape.Node_Index,
	kind:   Refusal_Kind,
	group:  Refusal_Group,
}

// The error of any overlay mutation or commit call.
Error :: union {
	Refusal,
	tape.Fault,
	tape.Exceeded,
	tape.Bad_Option,
	runtime.Allocator_Error,
}

@(private = "file")
@(require_results)
refusal_group :: proc "contextless" (kind: Refusal_Kind) -> Refusal_Group {
	switch kind {
	case .None, .No_Document, .Partial_Document, .Bad_Handle, .Bad_Path, .Wrong_Container,
	     .Bad_Position, .Bad_Order, .Bad_Xml_Comment, .Bad_Name, .Void_Content, .Root_Shape,
	     .Empty_Markup_Array, .Nested_Markup_Array, .Text_Markup, .Fact_No_Place,
	     .Unspellable_Value, .Invalid_Result, .Unsupported:
		return .Format_Impossible
	case .Layout_Reflow_Needed:
		return .Layout_Conflict
	case .Alias_Edit_Requires_Reflow:
		return .Alias_Unshare
	case .Formula_Cell:
		return .Formula_Protected
	}
	return .Format_Impossible
}

// Constructs a `Refusal` error with its group.
@(require_results)
refuse :: proc "contextless" (kind: Refusal_Kind, detail := "", node := tape.NO_NODE, at := tape.NO_BYTE) -> Error {
	return Refusal{detail = detail, at = at, node = node, kind = kind, group = refusal_group(kind)}
}

// Formats an `edit.Error` into a human-readable owned string (freed with `delete(s, alloc)`),
// including actionable `--reflow`, `--edit-anchors`, and `--overwrite-formulas` hints for refusals.
@(require_results)
format_error :: proc(err: Error, alloc := context.allocator) -> string {
	switch e in err {
	case Refusal:
		detail := e.detail if e.detail != "" else "edit refused"
		#partial switch e.group {
		case .Layout_Conflict:
			out, _ := strings.concatenate({detail, " (re-run with --reflow)"}, alloc)
			return out
		case .Alias_Unshare:
			if strings.contains(detail, "editing an anchored node") || strings.contains(detail, "renaming an anchored YAML key") {
				out, _ := strings.concatenate({detail, " (re-run with --reflow to unshare, or --edit-anchors to update aliases too)"}, alloc)
				return out
			}
			out, _ := strings.concatenate({detail, " (re-run with --reflow; unshares this path only)"}, alloc)
			return out
		case .Formula_Protected:
			out, _ := strings.concatenate({detail, " (re-run with --overwrite-formulas)"}, alloc)
			return out
		}
		out, _ := strings.clone(detail, alloc)
		return out
	case tape.Exceeded:
		kind_msg: string
		switch e.kind {
		case .Depth:     kind_msg = "Exceeds the depth limit (--max-depth)"
		case .Nodes:     kind_msg = "Exceeds the node limit (--max-nodes)"
		case .Memory:    kind_msg = "Exceeds the memory limit (--max-memory)"
		case .Steps:     kind_msg = "Exceeds the step limit (--max-steps)"
		case .Expansion: kind_msg = "Exceeds the expansion limit (--expansion-limit)"
		case .None:      kind_msg = "Exceeds limit"
		}
		out, _ := strings.concatenate({"budget exceeded: ", kind_msg}, alloc)
		return out
	case tape.Fault, tape.Bad_Option:
		out, _ := strings.clone("invalid edit target or syntax", alloc)
		return out
	case runtime.Allocator_Error:
		out, _ := strings.clone("out of memory", alloc)
		return out
	}
	out, _ := strings.clone("edit failed", alloc)
	return out
}

// A half-open byte range `[lo, hi)` in source or output bytes.
Byte_Range :: struct {
	lo, hi: u64,
}

// Options controlling how an overlay is committed to bytes or a spliced `tape.Document`.
Options :: struct {
	// Resource budget applied to spliced fragment parsing and full rebuilds in `commit_document` / `splice_document`.
	budget:  tape.Budget,
	// Format-specific options (e.g. `tape.Yaml_Options` for YAML commit dialect).
	format:  tape.Format_Options,
	// Format tolerances forwarded into post-commit verification (e.g. XML `.Unread_Entities`).
	tolerate: tape.Tolerances,
	// Target format handle when committing to a sibling spec (e.g., JSON -> JSONC or JSON5). Nil uses `base.format`.
	target:  ^tape.Format,
	// Default indentation width for reflowed or newly inserted multiline values when no neighbour shows one (1..=8; 0 or > 8 defaults to 2).
	indent:  u8,
	// Opt-in flag (`--reflow`): when a layout cannot be expressed byte-locally, rewrite only the smallest enclosing
	// value in the target format's normal layout while keeping every byte outside byte-exact, and report the rewritten
	// output ranges in `Commit_Result.rewritten`. Group 1 refusals remain refused even when `reflow` is true.
	reflow:       bool,
	// Opt-in flag (`--edit-anchors`): allow editing a YAML anchor definition in place so every `*alias` and
	// `<<: *alias` referencing it follows the change. Default behavior refuses edits on live-aliased anchors;
	// `reflow` alone unshares them so aliases keep the original value.
	edit_anchors: bool,
	// Opt-in flag (`--overwrite-formulas`): allow overwriting spreadsheet formula cells (stripping `<f>` and
	// writing a literal value). Shared-formula masters remain refused to prevent orphaning slave cells.
	overwrite_formulas: bool,
	// Use tabs instead of spaces when no neighbour shows indentation.
	tab:     bool,
	// When true, `commit_document` / `splice_document` marks the returned document `.Owns_Src`, takes ownership of
	// `Commit_Result.bytes`, and clears `Commit_Result.bytes = nil` so `tape.destroy_document` frees it once.
	own_src: bool,
}

// One spliced region produced by a composer, mapping a replaced base node/range to its new byte range in `bytes`.
// Used by `commit_document` (`walk_fragment` incremental tape splice) to re-walk only the modified bytes.
Splice_Record :: struct {
	src_lo:       u64,             // start byte in `base.src`
	src_hi:       u64,             // end byte in `base.src`
	dst_lo:       u64,             // start byte in `Commit_Result.bytes`
	dst_hi:       u64,             // end byte in `Commit_Result.bytes`
	base_node:    tape.Node_Index, // base node replaced (or container whose child was inserted/deleted)
	// True when the edit replaces the single subtree `base_node` in place with a single value (including same-node
	// fact edits that stay within its value range). False when structural container edits (insert/delete/reorder)
	// changed the parent container, in which case `base_node` is that enclosing container to re-walk.
	subtree_only: bool,
	// True forces a full rebuild (e.g., XML DTD/xmlns mutation or TOML cross-section structural move);
	// false permits incremental re-walk in context.
	full_rewalk:  bool,
}

// One anchor/alias unshare event performed under `Options.reflow = true` (e.g. YAML anchor/alias unsharing).
Unshare_Event :: struct {
	anchor: string, // anchor name without `&`/`*` (or `<<` for merge-key expansion)
	path:   string, // jq-style path to the unshared node (e.g. `.web`, `.defaults`, `.items[0]`)
	detail: string, // human-readable summary of how the node was unshared
}

// Clones `src` unshare events into `allocator`.
@(require_results)
clone_unshare_events :: proc(src: []Unshare_Event, allocator: runtime.Allocator) -> (out: []Unshare_Event, err: runtime.Allocator_Error) {
	if len(src) == 0 {
		return nil, nil
	}
	res := make([]Unshare_Event, len(src), allocator) or_return
	filled := 0
	ok := false
	defer if !ok {
		for u in res[:filled] {
			delete(u.anchor, allocator)
			delete(u.path, allocator)
			delete(u.detail, allocator)
		}
		delete(res, allocator)
	}
	for u, i in src {
		a := strings.clone(u.anchor, allocator) or_return
		p, perr := strings.clone(u.path, allocator)
		if perr != nil {
			delete(a, allocator)
			return nil, perr
		}
		d, derr := strings.clone(u.detail, allocator)
		if derr != nil {
			delete(a, allocator)
			delete(p, allocator)
			return nil, derr
		}
		res[i] = {anchor = a, path = p, detail = d}
		filled = i + 1
	}
	ok = true
	return res, nil
}

// Output of `commit`: the edited bytes, dropped fact kinds, any reflow-rewritten output ranges, splice records
// for incremental tape splicing, and any anchor/alias unshare events performed under `--reflow`.
Commit_Result :: struct {
	bytes:     []u8,
	dropped:   tape.Facts,
	rewritten: []Byte_Range,
	splices:   []Splice_Record,
	unshared:  []Unshare_Event,
	allocator: runtime.Allocator,
}

// Frees all buffers owned by `res` and zeroes it.
destroy_commit_result :: proc(res: ^Commit_Result) {
	if res == nil {
		return
	}
	if res.allocator.procedure != nil {
		delete(res.bytes, res.allocator)
		delete(res.rewritten, res.allocator)
		delete(res.splices, res.allocator)
		for u in res.unshared {
			delete(u.anchor, res.allocator)
			delete(u.path, res.allocator)
			delete(u.detail, res.allocator)
		}
		delete(res.unshared, res.allocator)
	}
	res^ = {}
}

// Context passed to a format's `walk_fragment` callback so it can re-walk a single spliced byte range in place.
Fragment_Context :: struct {
	base:       ^tape.Document, // original immutable document (for DTD, scopes, header keys, format options)
	base_node:  tape.Node_Index, // node being replaced (or enclosing container)
	base_depth: u32,             // open container depth above `base_node`
	budget:     tape.Budget,     // effective budget propagated from `Options.budget`
}

// The mini-tape produced by a format's `walk_fragment` callback for one edited byte range.
// Node offsets (`Node.lo`, `Fact.lo`) are already absolute byte offsets into the new `src` buffer.
// `Fact.node` and `Child_Count.node` are relative to `nodes[0]` (0-based within this fragment).
Fragment_Tape :: struct {
	nodes:      []tape.Node,
	facts:      []tape.Fact,
	counts:     []tape.Child_Count,
	present:    tape.Facts,
	root_close: u64,
	// Optional full replacement document when a format cannot splice incrementally (e.g., XML DTD/xmlns change).
	full_doc:   Maybe(tape.Document),
	allocator:  runtime.Allocator,
}

destroy_fragment_tape :: proc(ft: ^Fragment_Tape) {
	if ft == nil {
		return
	}
	if ft.allocator.procedure != nil {
		delete(ft.nodes, ft.allocator)
		delete(ft.facts, ft.allocator)
		delete(ft.counts, ft.allocator)
	}
	if doc, ok := &ft.full_doc.?; ok {
		tape.destroy_document(doc)
	}
	ft^ = {}
}

// Format-supplied callback that walks ONLY `src[range.lo:range.hi]` in `ctx` and produces a `Fragment_Tape`.
Fragment_Walker :: #type proc(
	data: rawptr,
	src: []u8,
	range: Byte_Range,
	ctx: Fragment_Context,
	allocator: runtime.Allocator,
) -> (Fragment_Tape, tape.Error)

// Format-supplied fallback full builder used when a splice has `full_rewalk = true` or changes the root.
Full_Builder :: #type proc(
	data: rawptr,
	src: []u8,
	allocator: runtime.Allocator,
) -> (tape.Document, tape.Error)
