package edit

import "base:runtime"
import "core:strings"
import "stury:lib/core/tape"

// Errors and refusal groups for lib/ops/edit.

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
	Anchor_Edit_Requires_Reflow,
	// Group 4: Formula_Protected (accepted under `Options.overwrite_formulas = true`).
	Formula_Cell,
}

// Structured edit refusal with its detail message, optional source byte offset, kind, and group.
Refusal :: struct {
	detail: string,
	at:     u64,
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
	case .Alias_Edit_Requires_Reflow, .Anchor_Edit_Requires_Reflow:
		return .Alias_Unshare
	case .Formula_Cell:
		return .Formula_Protected
	}
	return .Format_Impossible
}

// Constructs a `Refusal` error with its group.
@(require_results)
refuse :: proc "contextless" (kind: Refusal_Kind, detail := "", at := tape.NO_BYTE) -> Error {
	return Refusal{detail = detail, at = at, kind = kind, group = refusal_group(kind)}
}

// Formats a `tape.Budget_Kind` exceeded message including its CLI flag suffix into `buf`.
@(require_results)
budget_exceeded_message :: proc "contextless" (buf: []u8, kind: tape.Budget_Kind) -> string {
	base := tape.error_message(buf, tape.Exceeded{at = tape.NO_BYTE, kind = kind}, nil)
	suffix := ""
	#partial switch kind {
	case .Depth:     suffix = " (--max-depth)"
	case .Nodes:     suffix = " (--max-nodes)"
	case .Memory:    suffix = " (--max-memory)"
	case .Steps:     suffix = " (--max-steps)"
	case .Expansion: suffix = " (--expansion-limit)"
	}
	if suffix == "" || len(base) >= len(buf) {
		return base
	}
	n := len(base)
	n += copy(buf[n:], suffix)
	return string(buf[:n])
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
			hint := " (re-run with --reflow to unshare, or --edit-anchors to update aliases too)" if e.kind == .Anchor_Edit_Requires_Reflow else " (re-run with --reflow; unshares this path only)"
			out, _ := strings.concatenate({detail, hint}, alloc)
			return out
		case .Formula_Protected:
			out, _ := strings.concatenate({detail, " (re-run with --overwrite-formulas)"}, alloc)
			return out
		}
		out, _ := strings.clone(detail, alloc)
		return out
	case tape.Exceeded:
		buf: [128]u8 = ---
		out, _ := strings.concatenate({"budget exceeded: ", budget_exceeded_message(buf[:], e.kind)}, alloc)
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
