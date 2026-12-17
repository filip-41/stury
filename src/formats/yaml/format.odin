package yaml

import "stury:lib/core/tape"

// YAML 1.2 format handles, node spelling layout, container bounds (`close_end`), and spelled style flags.

// A YAML grammar variant. Both resolve scalars according to `Yaml_Options.dialect` (default: YAML 1.2 Core Schema
// `!!str`, `!!int`, `!!float`, `!!bool`, `!!null`, `!!binary`); `.Yaml_Merge` also applies `<<` mapping merge keys
// during the walk.
Spec :: enum u8 {
	Yaml_1_2,
	Yaml_Merge,
}

// Options of a YAML read. `budget` limits depth, nodes, memory, steps and alias `expansion`. `format` takes
// `tape.Yaml_Options` (nil defaults to `.Core`), refusing another format's options as `Bad_Option{"format"}`.
// YAML refuses `.Invalid_Utf8` as `Bad_Option{"tolerate"}` and ignores tolerances for constructs it does not have.
Options :: tape.Options

@(private)
dialect_of :: #force_inline proc "contextless" (opts: Options) -> tape.Yaml_Dialect {
	y, _ := opts.format.(tape.Yaml_Options)
	return y.dialect
}

@(private)
effective_spec_yaml :: #force_inline proc "contextless" (spec: Spec, y: tape.Yaml_Options) -> Spec {
	if spec == .Yaml_1_2 && y.dialect == .Yaml_1_1 && !y.no_merge {
		return .Yaml_Merge
	}
	return spec
}

@(private)
effective_spec :: #force_inline proc "contextless" (spec: Spec, opts: Options) -> Spec {
	y, _ := opts.format.(tape.Yaml_Options)
	return effective_spec_yaml(spec, y)
}

// Central base Format_Id for YAML specs (14..15: Yaml_1_2, Yaml_Merge).
@(private)
ID :: tape.FORMAT_ID_YAML

// Fact kinds recorded by YAML walks.
@(private)
FACTS :: tape.COMMENTS + {.Tag, .Anchor, .Alias, .Style, .Directive}

// Format capabilities: YAML values depend on document context (anchors/directives/indentation), keys are judged at
// object close under `.Last`/`.Refuse`, plain unflagged `.Number` tokens (`Number_Spelling.Plain == 0`) are strict
// RFC 8259 JSON numbers, and inputs are UTF-8 text.
@(private)
CAPS :: tape.Caps{.Json_Numbers}

@(private, rodata)
FORMATS := [Spec]tape.Format {
	.Yaml_1_2 = {
		name      = "yaml",
		id        = ID + tape.Format_Id(Spec.Yaml_1_2),
		facts     = FACTS,
		caps      = CAPS,
		options   = .Yaml,
		dups      = .Last,
		refuses   = {.Invalid_Utf8},
		bounds    = bounds,
		decode    = text_decoded,
		number    = number_value,
		same_text = same_text,
		key_hash  = key_hash,
		room      = decode_room,
		close_end = close_end,
	},
	.Yaml_Merge = {
		name      = "yaml-merge",
		id        = ID + tape.Format_Id(Spec.Yaml_Merge),
		facts     = FACTS,
		caps      = CAPS,
		options   = .Yaml,
		dups      = .Last,
		refuses   = {.Invalid_Utf8},
		bounds    = bounds,
		decode    = text_decoded,
		number    = number_value,
		same_text = same_text,
		key_hash  = key_hash,
		room      = decode_room,
		close_end = close_end,
	},
}

// The format handle of `spec`, to pass to `tape` / `schema` / `write` / `edit` calls, or nil when `spec` is out of range.
as :: proc "contextless" (spec: Spec) -> ^tape.Format {
	return &FORMATS[spec] if spec <= max(Spec) else nil
}

// The services of the YAML specs beyond the node readers: `reads` returns the runtime read table for a caller picking
// the spec via its handle.
reads :: proc "contextless" (spec: Spec) -> ^tape.Reads {
	return tape.format_reads(Spec, ID, validate, build, scan, Records, records_open, records_validate, records_next, records_scan) if spec <= max(Spec) else nil
}

// Container spelling flag inside `tape.CONTAINER_STYLE` (`0x6000`) indicating a `[...]` or `{...}` flow collection
// (as opposed to block collections and single-pair implicit mappings inside flow sequences).
@(private)
STYLE_FLOW :: u16(1 << 13)

// Explicit block-scalar indentation bits packed into bits `6..10` + `14..15` (`1..127`; `0` = auto-detected), clear
// of `tape.SPELLING_SHARED` (bits `0..4`), `tape.TEXT_STYLE` (bits `11..13`), and `tape.NUMBER_KIND` (bits `0..3`).
@(private)
BLOCK_INDENT_MASK :: u16((0x1F << 6) | (0x3 << 14))

@(private)
MAX_BLOCK_INDENT :: 127

// Flag on `Number_Spelling.Block_Num` (bit 5, free of `SPELLING_SHARED`, `TEXT_STYLE`, `NUMBER_KIND`, and
// `BLOCK_INDENT_MASK`) marking a YAML 1.1 legacy `0[0-7_]+` octal block scalar.
@(private)
BLOCK_NUM_OCTAL :: u16(1 << 5)

// How a `.Number` node is written, stored in bits `0..3` (`tape.NUMBER_KIND`). Values with `tape.NUMBER_TEXT` (`>= 8`)
// carry their scalar text style in `tape.TEXT_STYLE` (`bits 11..13`) and do not share digit-count bits; `Block_*` also
// pack explicit block indentation (`1..127`) in `BLOCK_INDENT_MASK` (`bits 6..10` + `14..15`).
@(private)
Number_Spelling :: enum u16 {
	Plain               = 0,  // unquoted RFC 8259 decimal
	Decimal             = 1,  // non-strict YAML decimal (`007`, `+3`, `.5`, `5.`, `-00`, `1_000`, `1_234.56`)
	Hex                 = 2,  // unquoted `0x...` / `±0x...` (`tape.NUMBER_HEX`)
	Octal               = 3,  // unquoted `0o...` or YAML 1.1 `±0[0-7_]+` (`tape.NUMBER_OCTAL`)
	Binary              = 4,  // unquoted YAML 1.1 `±0b[0-1_]+` (`tape.NUMBER_BINARY`)
	Inf                 = 5,  // unquoted `.inf`, `+.Inf`, `-.INF`
	Nan                 = 6,  // unquoted `.nan`, `.NaN`, `.NAN`
	Forced_Float        = 7,  // unquoted decimal/radix coerced by `!!float`
	Quoted_Decimal      = 8,  // single/double-quoted `!!int` or `!!float` decimal (`tape.NUMBER_TEXT`)
	Quoted_Hex          = 9,  // single/double-quoted `0x...` under `!!int`/`!!float`
	Quoted_Octal        = 10, // single/double-quoted `0o...` or YAML 1.1 `±0[0-7_]+` under `!!int`/`!!float`
	Quoted_Inf          = 11, // single/double-quoted `.inf` under `!!float`
	Quoted_Nan          = 12, // single/double-quoted `.nan` under `!!float`
	Quoted_Forced_Float = 13, // single/double-quoted decimal/radix coerced by `!!float`
	Block_Num           = 14, // block scalar under `!!int` or `!!float` (decimal/radix/inf/nan)
	Block_Forced_Float  = 15, // block scalar integer coerced by `!!float`
}

#assert(u16(Number_Spelling.Hex) == tape.NUMBER_HEX)
#assert(u16(Number_Spelling.Octal) == tape.NUMBER_OCTAL)
#assert(u16(Number_Spelling.Binary) == tape.NUMBER_BINARY)
#assert(u16(Number_Spelling.Forced_Float) & tape.NUMBER_TEXT == 0)
#assert(u16(Number_Spelling.Quoted_Decimal) & tape.NUMBER_TEXT != 0)
#assert(u16(max(Number_Spelling)) <= tape.NUMBER_KIND)
#assert(BLOCK_INDENT_MASK & (tape.SPELLING_SHARED | tape.TEXT_STYLE | tape.NUMBER_KIND | BLOCK_NUM_OCTAL) == 0)
#assert(BLOCK_NUM_OCTAL & (tape.SPELLING_SHARED | tape.TEXT_STYLE | tape.NUMBER_KIND) == 0)

@(private)
text_style_of :: #force_inline proc "contextless" (spelling: u16) -> tape.Style {
	k := (spelling & tape.TEXT_STYLE) >> tape.TEXT_STYLE_SHIFT
	return tape.Style(u16(tape.Style.Plain) + (0 if k == 7 else k))
}

@(private)
is_block_scalar_style :: #force_inline proc "contextless" (s: tape.Style) -> bool {
	return s == .Literal || s == .Folded
}

// Encodes explicit block indentation `ci` (`1..127`) into bits `6..10` + `14..15` without touching bits `0..5` or
// `11..13` (`tape.TEXT_STYLE`). Zero encodes auto-detected indentation.
@(private)
block_indent_bits :: #force_inline proc "contextless" (ci: int) -> u16 {
	u := u16(ci)
	return ((u & 0x1F) << 6) | (((u >> 5) & 0x3) << 14)
}

// Returns the explicit block indentation (`1..127`), or `-1` when auto-detected.
@(private)
block_explicit_indent :: #force_inline proc "contextless" (spelling: u16) -> int {
	v := int(((spelling >> 6) & 0x1F) | (((spelling >> 14) & 0x3) << 5))
	return v if v != 0 else -1
}

@(private)
number_is_quoted :: #force_inline proc "contextless" (nk: Number_Spelling) -> bool {
	return nk >= .Quoted_Decimal && nk <= .Quoted_Forced_Float
}

@(private)
number_is_block :: #force_inline proc "contextless" (nk: Number_Spelling) -> bool {
	return nk >= .Block_Num
}

@(private)
number_is_forced_float :: #force_inline proc "contextless" (nk: Number_Spelling) -> bool {
	return nk == .Forced_Float || nk == .Quoted_Forced_Float || nk == .Block_Forced_Float
}

// Scalar byte-bounds around `t`'s span: `(1, 1)` for single- or double-quoted scalars (and quoted numbers) whose span
// starts past their opening quote and ends before their closing quote; `(0, 0)` for plain and block scalars.
@(private)
bounds :: proc "contextless" (src: []u8, t: tape.Token) -> (head, tail: u8) {
	if t.kind > .Plain {
		return 0, 0
	}
	if t.kind == .Number {
		if number_is_quoted(Number_Spelling(t.spelling & tape.NUMBER_KIND)) {
			return 1, 1
		}
		return 0, 0
	}
	q := u8(t.spelling & tape.SPELLING_QUOTED != 0)
	return q, q
}

@(private)
is_flow :: #force_inline proc "contextless" (doc: ^tape.Document, n: tape.Node) -> bool {
	return n.spelling & tape.CONTAINER_STYLE == STYLE_FLOW
}

// The offset just past container `at` of `doc` in `doc.src`. Handles in-order containers iteratively as well as
// out-of-order children emitted by aliases and `<<` merge keys, with a fixed local unwind stack so deep chains cannot
// grow the native call stack.
@(private)
close_end :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> (u64, bool) #no_bounds_check {
	if at == tape.ROOT {
		return doc.root_close, true
	}
	if .Held in doc.flags {
		return 0, false
	}
	ordered := .Alias not_in doc.present && doc.format != &FORMATS[.Yaml_Merge]
	Close_Frame :: struct {
		aliases: int,
		flows:   int,
	}
	unwind: [256]Close_Frame = ---
	sp := 0
	flows := 0
	end: u64
	j := at
	for {
		n := doc.nodes[j]
		if n.kind <= .Plain {
			_, tail := bounds(doc.src, n)
			end = n.lo + u64(n.n) + u64(tail)
			break
		}
		flow := is_flow(doc, n)
		if flow {
			flows += 1
		}
		if n.n <= 1 {
			end = n.lo + u64(flow)
			break
		}
		if ordered {
			last := j + 1
			for k := last; k < j + tape.Node_Index(n.n); k = tape.node_after(doc, k) {
				last = k
			}
			j = last
			continue
		}
		last, authored, aliases := j + 1, tape.NO_NODE, 0
		floor := n.lo
		limit := j + tape.Node_Index(n.n)
		for k := last; k < limit; k = tape.node_after(doc, k) {
			last = k
			lo := doc.nodes[k].lo
			if lo < floor || lo < doc.nodes[k - 1].lo || k - 1 != j && (lo == floor || lo == doc.nodes[k - 1].lo) {
				aliases += 1
			} else {
				authored, aliases, floor = k, 0, lo
			}
		}
		if flow && (aliases > 0 || doc.format == &FORMATS[.Yaml_Merge]) {
			end = flow_close_end(doc.src, n.lo)
			flows -= 1
			break
		}
		if aliases > 0 {
			if authored == tape.NO_NODE || sp == len(unwind) {
				end = past_aliases(doc.src, n.lo, aliases)
				break
			}
			unwind[sp] = {aliases = aliases, flows = flows}
			sp += 1
			flows = 0
			j = authored
			continue
		}
		j = last
	}
	for {
		end = past_flow_closes(doc.src, end, flows)
		if sp == 0 {
			return end, true
		}
		sp -= 1
		end = past_aliases(doc.src, end, unwind[sp].aliases)
		flows = unwind[sp].flows
	}
}

@(private = "file")
past_flow_closes :: proc "contextless" (src: []u8, from: u64, flows: int) -> u64 #no_bounds_check {
	at := from
	for _ in 0 ..< flows {
		bracket: for at < u64(len(src)) {
			switch src[at] {
			case ' ', '\t', '\r', '\n', ',':
				at += 1
			case '#':
				if at == 0 || src[at - 1] == ' ' || src[at - 1] == '\t' || src[at - 1] == '\r' || src[at - 1] == '\n' {
					for at < u64(len(src)) && src[at] != '\n' && src[at] != '\r' {
						at += 1
					}
				} else {
					at += 1
					break bracket
				}
			case:
				at += 1
				break bracket
			}
		}
	}
	return at
}

// The byte past the `count`th alias name from `from` in a block collection.
@(private = "file")
past_aliases :: proc "contextless" (src: []u8, from: u64, count: int) -> u64 #no_bounds_check {
	end := from
	for _ in 0 ..< count {
		at := end
		for at < u64(len(src)) {
			switch src[at] {
			case ' ', '\t', '\r', '\n', ',', ':', '?', '-', '<', '[', ']':
				at += 1
				continue
			case '#':
				if at == 0 || src[at - 1] == ' ' || src[at - 1] == '\t' || src[at - 1] == '\r' || src[at - 1] == '\n' {
					for at < u64(len(src)) && src[at] != '\n' && src[at] != '\r' {
						at += 1
					}
					continue
				}
			}
			break
		}
		if at >= u64(len(src)) || src[at] != '*' {
			return end
		}
		at += 1
		for at < u64(len(src)) {
			b := src[at]
			if b == ' ' || b == '\t' || b == '\r' || b == '\n' || b == ',' || b == '[' || b == ']' || b == '{' || b == '}' {
				break
			}
			at += 1
		}
		end = at
		for end < u64(len(src)) && (src[end] == ' ' || src[end] == ',') {
			end += 1
		}
		if end < u64(len(src)) && src[end] == ']' {
			end += 1
		} else {
			end = at
		}
	}
	return end
}

// The byte past the closing bracket of the flow collection opening at `lo` in `src`.
@(private)
flow_close_end :: proc "contextless" (src: []u8, lo: u64) -> u64 #no_bounds_check {
	depth := 0
	at := lo
	for at < u64(len(src)) {
		c := src[at]
		at += 1
		switch c {
		case '[', '{':
			depth += 1
		case ']', '}':
			depth -= 1
			if depth == 0 {
				return at
			}
		case '"', '\'':
			for at < u64(len(src)) {
				b := src[at]
				if c == '"' && b == '\\' {
					at += 2
					continue
				}
				if b == c {
					if c == '\'' && at + 1 < u64(len(src)) && src[at + 1] == '\'' {
						at += 2
						continue
					}
					at += 1
					break
				}
				at += 1
			}
		case '#':
			if at >= 2 && (src[at - 2] == ' ' || src[at - 2] == '\t' || src[at - 2] == '\r' || src[at - 2] == '\n') {
				for at < u64(len(src)) && src[at] != '\n' && src[at] != '\r' {
					at += 1
				}
			}
		}
	}
	return min(at, u64(len(src)))
}

// Marks `.Styles` (and `.Dates` under YAML 1.1) on a built or scanned YAML document and records `.Style` (and `.Tag`
// when any node spells a date) in `doc.present`.
@(private)
spelled_present :: #force_inline proc "contextless" (doc: tape.Document, err: tape.Error, dated := false) -> (tape.Document, tape.Error) {
	doc := doc
	if err != nil || len(doc.nodes) == 0 {
		return doc, err
	}
	doc.flags += {.Styles}
	doc.present += {.Style}
	if dated {
		spelled_present_dates(&doc)
	}
	return doc, nil
}

@(private = "file", cold)
spelled_present_dates :: proc "contextless" (doc: ^tape.Document) #no_bounds_check {
	doc.flags += {.Dates}
	if .Tag not_in doc.present {
		for n in doc.nodes {
			if n.kind == .String && n.role == .Value && n.spelling & tape.TEXT_STYLE == tape.STYLE_DATED {
				doc.present += {.Tag}
				break
			}
		}
	}
}
