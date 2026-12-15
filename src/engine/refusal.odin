package engine

import "core:strings"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// Shared human-readable refusal diagnostics for cross-format writes, used by both CLI and C ABI.

NON_FINITE_JSON_MSG :: "non-finite number cannot be spelled in JSON"

@(private = "file")
tabular_table_of :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> (tape.Table, bool) {
	if doc == nil || doc.ext == nil {
		return {}, false
	}
	ext, is_tab := &doc.ext.format.(tape.Tabular_Ext)
	if !is_tab {
		return {}, false
	}
	lo, hi := 0, len(ext.tables)
	for lo < hi {
		mid := lo + (hi - lo) >> 1
		if ext.tables[mid].node < at {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	if lo < len(ext.tables) && ext.tables[lo].node == at {
		return ext.tables[lo], true
	}
	return {}, false
}

@(private = "file")
columnar_is_empty :: proc(doc: ^tape.Document, root: tape.Node_Index) -> bool {
	if doc == nil || root == tape.NO_NODE || uint(root) >= uint(len(doc.nodes)) {
		return false
	}
	rn := doc.nodes[root]
	if rn.kind == .Object {
		return tape.child_count(doc, root, rn) == 0
	}
	if rn.kind != .Array {
		return false
	}
	if tape.child_count(doc, root, rn) == 0 {
		return true
	}
	if tbl, is_tbl := tabular_table_of(doc, root); is_tbl {
		return tbl.keys_n == 0
	}
	end := root + tape.Node_Index(rn.n)
	if int(end) > len(doc.nodes) {
		end = tape.Node_Index(len(doc.nodes))
	}
	child := root + 1
	for child < end {
		cn := doc.nodes[child]
		if cn.kind != .Object || tape.child_count(doc, child, cn) > 0 {
			return false
		}
		after := tape.node_after(doc, child)
		if after <= child {
			break
		}
		child = after
	}
	return true
}

@(private = "file")
refusal_node_depth :: proc(doc: ^tape.Document, target: tape.Node_Index, root: tape.Node_Index) -> int {
	if doc == nil || target == tape.NO_NODE || target == root || int(target) >= len(doc.nodes) || int(root) >= len(doc.nodes) {
		return 0
	}
	cur := root
	depth := 0
	for cur != target && int(cur) < len(doc.nodes) {
		n := doc.nodes[cur]
		if n.kind != .Array && n.kind != .Object {
			break
		}
		end := cur + tape.Node_Index(n.n)
		if int(end) > len(doc.nodes) {
			end = tape.Node_Index(len(doc.nodes))
		}
		child := cur + 1
		if n.kind == .Array {
			if tbl, is_tbl := tabular_table_of(doc, cur); is_tbl {
				if tbl.width != 0 && target >= tbl.first_row && target < end {
					stride := tape.Node_Index(tbl.width + 1)
					row_node := tbl.first_row + ((target - tbl.first_row) / stride) * stride
					if row_node == target {
						return depth + 1
					}
					if row_node < end {
						cur = row_node
						depth += 1
						continue
					}
				}
				child = tbl.first_row
			}
		}
		found := false
		for child < end {
			if child == target {
				return depth + 1
			}
			after := tape.node_after(doc, child)
			if after <= child {
				break
			}
			if child < target && target < after {
				cur = child
				depth += 1
				found = true
				break
			}
			child = after
		}
		if !found {
			break
		}
	}
	return depth
}

@(require_results)
write_refusal_message :: proc(
	e: ops_write.Refused,
	doc: ^tape.Document,
	to: Spec,
	root := tape.ROOT,
	depth := -1,
) -> string {
	msgs := [ops_write.Refusal]string{
		.No_Spelling = "value cannot be spelled in target format",
		.Not_A_Table = "target format requires an array of table rows",
		.Row_Keys    = "row keys do not match table header",
		.Partial     = "cannot write partial value",
		.Malformed   = "malformed output sequence",
	}
	has_node := doc != nil && e.node != tape.NO_NODE && int(e.node) < len(doc.nodes)
	eff_depth := depth
	if e.why == .Not_A_Table && has_node {
		nk := doc.nodes[e.node].kind
		if nk == .Array || nk == .Object {
			if eff_depth < 0 {
				eff_depth = refusal_node_depth(doc, e.node, root)
			}
			if eff_depth >= 2 {
				return "nested array or object cannot be spelled as a table cell"
			}
		}
		return msgs[e.why]
	}
	if e.why != .No_Spelling || !has_node || to == nil {
		return msgs[e.why]
	}
	te, ok := entry_of_spec(to)
	if !ok {
		return msgs[e.why]
	}
	nk := doc.nodes[e.node].kind
	switch te.family {
	case .Toml:
		if e.node == root && nk != .Object { return "TOML root must be an object" }
		if nk == .Null { return "TOML does not support null values" }
		if nk == .Bytes { return "binary byte string cannot be represented in TOML" }
		if nk == .Number { return "number cannot be represented in TOML" }
		if nk == .String || nk == .Plain { return "string cannot be represented in TOML" }
	case .Xml:
		if e.node == root { return "XML requires a single-key root object (or pass --root NAME)" }
		if nk == .Null { return "null cannot be spelled in XML" }
		if nk == .Array { return "array value cannot be spelled in XML" }
		if nk == .Number { return "non-finite number cannot be spelled in XML" }
		if nk == .String {
			if doc.nodes[e.node].role == .Key {
				kbuf: [256]u8 = ---
				if ktext, kok := tape.node_text(doc, e.node, kbuf[:]); kok {
					if colon := strings.index_byte(ktext, ':'); colon > 0 && colon + 1 < len(ktext) {
						pfx := ktext[:colon]
						if pfx != "xml" && pfx != "xmlns" {
							return "XML namespace prefix has no xmlns binding (namespace declarations are lost when converting through non-XML formats)"
						}
					}
				}
			}
			return "invalid XML name or character"
		}
	case .Html:
		if e.node == root && nk != .Object { return "HTML requires a root object" }
	case .Json:
		if doc.nodes[e.node].role == .Key && ((nk != .String && nk != .Plain) || doc.nodes[e.node].spelling & tape.SPELLING_LAX == 0) {
			return "duplicate or unspellable object key in JSON"
		}
		if nk == .Number {
			if num, nok := tape.node_number(doc, e.node); nok && (num.kind == .Int || num.kind == .Uint) {
				return "integer cannot be represented without precision loss in canonical JCS"
			}
			return NON_FINITE_JSON_MSG
		}
		if nk == .String || nk == .Plain {
			return "invalid UTF-8 string cannot be spelled in JSON"
		}
	case .Yaml:
		if nk == .Number { return "number cannot be spelled in target YAML dialect" }
		if nk == .True || nk == .False || nk == .Null { return "non-string scalar cannot be spelled in target YAML dialect" }
	case .Dsv:
		if nk == .Null { return "lone null cell cannot be spelled in delimited format" }
		if nk == .Bytes { return "binary byte string cannot be spelled in delimited format" }
		if nk == .Number { return "non-finite number cannot be spelled in delimited format" }
		if nk == .String || nk == .Plain { return "cell contains characters unspellable in target delimited format" }
	case .Sheet:
		if e.node != root && (nk == .Array || nk == .Object) {
			return "nested array or object cannot be spelled as a table cell"
		}
		if nk == .Number { return "non-finite or out-of-range number cannot be spelled in spreadsheet" }
		if nk == .String || nk == .Plain { return "string contains characters unspellable in spreadsheet XML" }
		if nk == .Bytes { return "binary byte string cannot be spelled as a spreadsheet cell" }
		if e.node == root { return "document cannot be spelled as a spreadsheet (exceeds sheet limits or unsupported root shape)" }
	case .Parquet:
		if e.node == root && (nk == .Array || nk == .Object) && columnar_is_empty(doc, root) {
			return "Parquet requires at least one column (cannot infer schema from empty input)"
		}
		if e.node != root {
			return "column values have incompatible types for Parquet"
		}
	case .Arrow:
		if e.node == root && (nk == .Array || nk == .Object) && columnar_is_empty(doc, root) {
			return "Arrow requires at least one column (cannot infer schema from empty input)"
		}
		if e.node != root {
			return "column values have incompatible types for Arrow"
		}
	case .Dotenv:
		if e.node == root && nk != .Object { return "dotenv root must be an object" }
		if e.node != root && (nk == .Array || nk == .Object) { return "dotenv supports flat scalar key-value pairs only" }
		if nk == .Bytes { return "binary byte string cannot be represented in dotenv" }
		if ((nk == .String || nk == .Plain) && doc.nodes[e.node].role == .Key) || (e.node == root && nk == .Object) {
			return "invalid dotenv variable name"
		}
		if nk == .Number { return "non-finite number cannot be represented in dotenv" }
	case .Ini:
		if e.node == root && nk != .Object { return "INI root must be an object" }
		if e.node != root && nk == .Object { return "INI sections cannot contain nested objects" }
		if nk == .Array || nk == .Null { return "INI does not support arrays or null values" }
		if nk == .Bytes { return "binary byte string cannot be represented in INI" }
		if nk == .String || nk == .Plain { return "invalid INI key, section name, or UTF-8 string" }
		if nk == .Number { return "non-finite number cannot be represented in INI" }
	case .Hcl:
		if e.node == root && nk != .Object { return "HCL root must be an object" }
		if nk == .Bytes { return "binary byte string cannot be represented in HCL" }
		if (nk == .String || nk == .Plain) && doc.nodes[e.node].role == .Key { return "invalid or duplicate HCL key" }
		if nk == .Number { return "non-finite number cannot be represented in HCL" }
		if nk == .String || nk == .Plain { return "invalid UTF-8 string cannot be represented in HCL" }
	case .Cbor:
		if nk == .Number { return "number cannot be encoded in CBOR" }
		if nk == .String || nk == .Plain { return "invalid UTF-8 string cannot be encoded in CBOR" }
		if nk == .Array || nk == .Object { return "container cannot be encoded in CBOR" }
	case .Msgpack:
		if nk == .Number { return "number out of range for MessagePack" }
		if nk == .String || nk == .Plain { return "string cannot be encoded in MessagePack" }
		if nk == .Bytes { return "byte string exceeds MessagePack size limit" }
		if nk == .Array || nk == .Object { return "container exceeds MessagePack limits" }
	}
	return msgs[e.why]
}
