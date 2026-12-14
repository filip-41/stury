// Shared binary-format test contracts (CBOR / MessagePack): neutral dumps, hex rule checks,
// non-string map keys, generated-item laws, piece-streaming laws, and binary record laws.
package testkit

import "core:fmt"
import "core:math/rand"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"

// A format spec paired with its `tape.Reads` table, for iterating across all specs of a binary format.
Binary_Spec :: struct {
	reads:  ^tape.Reads,
	format: ^tape.Format,
}

// Formatting options for `binary_dump` / `binary_dumped`.
Binary_Dump_Opts :: struct {
	show_cbor_simple: bool, // print non-zero `.Null` spelling as `simple(n)`
	show_ext_tags:    bool, // prefix nodes with `.Tag_Number` facts as `ext(n):`
	distinct_uint:    bool, // print `.Uint` as `u:%d` instead of `i:%d`
	decode_bytes:     bool, // decode `.Bytes` with `SPELLING_DECODE` (chunked CBOR byte strings)
}

// Decodes scalar node `at` of `doc` into `context.temp_allocator`, sizing the buffer by `text_room` / `n`.
node_text_temp :: proc(doc: ^tape.Document, at: tape.Node_Index) -> (string, bool) {
	buf := make([]u8, max(tape.text_room(doc, at), int(doc.nodes[at].n)), context.temp_allocator)
	return tape.node_text(doc, at, buf)
}

// Writes a neutral textual dump of node `i` of `doc` and returns the node index after its subtree.
binary_dump :: proc(b: ^strings.Builder, doc: ^tape.Document, i: tape.Node_Index, opts := Binary_Dump_Opts{}) -> tape.Node_Index {
	if opts.show_ext_tags {
		for f in tape.facts_of(doc, i) {
			if f.kind == .Tag_Number {
				if n, ok := tape.fact_number(doc, f); ok {
					fmt.sbprintf(b, "ext(%d):", i64(n.bits))
				}
			}
		}
	}
	node := doc.nodes[i]
	switch node.kind {
	case .Null:
		if opts.show_cbor_simple && node.spelling != 0 {
			fmt.sbprintf(b, "simple(%d)", int(node.spelling >> 1) - 1)
		} else {
			strings.write_string(b, "null")
		}
	case .False:
		strings.write_string(b, "false")
	case .True:
		strings.write_string(b, "true")
	case .Number:
		if node.role == .Key {
			s, _ := node_text_temp(doc, i)
			fmt.sbprintf(b, "%q", s)
			break
		}
		n, _ := tape.node_number(doc, i)
		switch n.kind {
		case .Int:
			fmt.sbprintf(b, "i:%d", i64(n.bits))
		case .Uint:
			fmt.sbprintf(b, "u:%d" if opts.distinct_uint else "i:%d", n.bits)
		case .Float:
			f := transmute(f64)n.bits
			if f != f {
				strings.write_string(b, "nan")
			} else {
				fmt.sbprintf(b, "f:%016x", n.bits)
			}
		case .Wide:
			strings.write_string(b, "wide")
		}
	case .Bytes:
		if node.role == .Key {
			s, _ := node_text_temp(doc, i)
			fmt.sbprintf(b, "%q", s)
			break
		}
		strings.write_string(b, "h:")
		payload := tape.span_bytes(doc, node.lo, node.n)
		if opts.decode_bytes && node.spelling & tape.SPELLING_DECODE != 0 {
			s, _ := doc.format.decode(doc.src, node, make([]u8, node.n, context.temp_allocator), nil)
			payload = transmute([]u8)s
		}
		for c in payload {
			fmt.sbprintf(b, "%02x", c)
		}
	case .String, .Plain:
		s, _ := node_text_temp(doc, i)
		fmt.sbprintf(b, "%q", s)
	case .Array, .Object:
		strings.write_byte(b, '[' if node.kind == .Array else '{')
		end := i + tape.Node_Index(node.n)
		k := i + 1
		for first := true; k < end; first = false {
			if !first {
				strings.write_byte(b, ',')
			}
			if node.kind == .Object {
				k = binary_dump(b, doc, k, opts)
				strings.write_byte(b, ':')
			}
			k = binary_dump(b, doc, k, opts)
		}
		strings.write_byte(b, ']' if node.kind == .Array else '}')
		return end
	case .End:
	}
	return i + 1
}

// Builds `src` into `context.temp_allocator` and returns its neutral `binary_dump`, or `code_of(err)` on failure.
binary_dumped :: proc(reads: ^tape.Reads, f: ^tape.Format, src: []u8, opts := tape.Options{}, dump_opts := Binary_Dump_Opts{}) -> string {
	doc, err := reads.build(f, src, opts, context.temp_allocator)
	if err != nil {
		return code_of(err)
	}
	b := strings.builder_make(context.temp_allocator)
	binary_dump(&b, &doc, tape.ROOT, dump_opts)
	return strings.to_string(b)
}

// A hex-encoded binary test case paired with its expected fault code (`""` accepts any fault).
Binary_Case :: struct {
	hex:  string,
	code: string,
}

// Verifies `validate`, `build`, and `find` all refuse `c.hex` with the same fault (and code `c.code` when non-empty).
binary_expect_refused :: proc(t: ^testing.T, reads: ^tape.Reads, f: ^tape.Format, c: Binary_Case, opts := tape.Options{}, loc := #caller_location) {
	src := hex(c.hex)
	err := reads.validate(f, src, opts, context.allocator)
	if !testing.expectf(t, err != nil, "%s was accepted under %s", c.hex, f.name, loc = loc) {
		return
	}
	if c.code != "" {
		testing.expectf(t, code_of(err) == c.code, "%s under %s: want %s, got %s", c.hex, f.name, c.code, code_of(err), loc = loc)
	}
	_, berr := reads.build(f, src, opts, context.temp_allocator)
	testing.expectf(t, same_refusal(berr, err), "%s: build %v vs validate %v", c.hex, berr, err, loc = loc)
	_, ferr := reads.find(f, src, {tape.Name("zz")}, {}, opts, context.temp_allocator)
	testing.expectf(t, same_refusal(ferr, err), "%s: find %v vs validate %v", c.hex, ferr, err, loc = loc)
}

// Verifies `validate` accepts `text` hex bytes.
binary_expect_read :: proc(t: ^testing.T, reads: ^tape.Reads, f: ^tape.Format, text: string, opts := tape.Options{}, loc := #caller_location) {
	err := reads.validate(f, hex(text), opts, context.allocator)
	testing.expectf(t, err == nil, "%s under %s: %v", text, f.name, err, loc = loc)
}

// ---------------------------------------------------------------------------
// Binary map-key contract tests (integer keys, multi-kind keys, find/member agreement)
// ---------------------------------------------------------------------------

// Verifies a 3-entry binary map `{1: "x", -100: "y", 18446744073709551615: "z"}` matches decimal `Name` lookups
// across `find`, `scan`, and `member`, preserves `.Number`/`.Key` nodes, and reports `"2"` as `.Missing`.
binary_expect_integer_keys :: proc(t: ^testing.T, reads: ^tape.Reads, f: ^tape.Format, src: []u8, check_max_u64_key := false, loc := #caller_location) {
	for c in ([?]struct {
		name, want: string,
	}{{"1", "x"}, {"-100", "y"}, {"18446744073709551615", "z"}}) {
		a, err := reads.find(f, src, {tape.Name(c.name)}, {}, {}, context.allocator)
		testing.expect_value(t, err, nil, loc = loc)
		testing.expectf(t, a.outcome == .Found && string(src[a.lo + u64(a.head):a.hi]) == c.want, "find %s: %v", c.name, a, loc = loc)
		demand, _ := tape.demand_of([][]tape.Step{{tape.Name(c.name)}}, allocator = context.temp_allocator)
		doc, serr := reads.scan(f, src, &demand, {}, {}, context.temp_allocator)
		testing.expect_value(t, serr, nil, loc = loc)
		at, p, _ := tape.answer({doc = &doc}, 0, 0)
		s, _ := node_text_temp(&doc, at)
		testing.expectf(t, p == .Found && s == c.want, "scan %s: %v %q", c.name, p, s, loc = loc)
	}
	doc, err := reads.build(f, src, {}, context.temp_allocator)
	testing.expect_value(t, err, nil, loc = loc)
	at, p := tape.member({doc = &doc}, tape.ROOT, "-100")
	s, _ := node_text_temp(&doc, at)
	testing.expectf(t, p == .Found && s == "y", "member: %v %q", p, s, loc = loc)
	testing.expect_value(t, doc.nodes[1].kind, tape.Kind.Number, loc = loc)
	testing.expect_value(t, doc.nodes[1].role, tape.Role.Key, loc = loc)
	if check_max_u64_key {
		key, _ := node_text_temp(&doc, 5)
		testing.expect_value(t, key, "18446744073709551615", loc = loc)
	}
	_, missing := tape.member({doc = &doc}, tape.ROOT, "2")
	testing.expect_value(t, missing, tape.Presence.Missing, loc = loc)
}

// Verifies `{1: "x", "1": "y"}` keeps two distinct keys under `.Refuse`, with `.First` -> `'x'` and `.Last` -> `'y'`.
binary_expect_two_kind_keys :: proc(t: ^testing.T, reads: ^tape.Reads, f: ^tape.Format, src: []u8, loc := #caller_location) {
	doc, err := reads.build(f, src, {dups = .Refuse}, context.temp_allocator)
	testing.expect_value(t, err, nil, loc = loc)
	testing.expect_value(t, len(doc.nodes), 5, loc = loc)
	first, _ := reads.find(f, src, {tape.Name("1")}, {}, {dups = .First}, context.allocator)
	last, _ := reads.find(f, src, {tape.Name("1")}, {}, {}, context.allocator)
	testing.expect(t, src[first.lo + 1] == 'x' && src[last.lo + 1] == 'y', loc = loc)
}

// Verifies `find_agrees_with_member` across all specs on multi-kind key hex texts plus a 12-pair map `big`.
binary_expect_find_member_two_kind_keys :: proc(
	t: ^testing.T, specs: []Binary_Spec, hex_texts: []string, big: []u8,
) {
	names := []string{"1", "a", "0"}
	for text in hex_texts {
		for s in specs {
			if !find_agrees_with_member(t, s.reads, s.format, hex(text), names, text) {
				return
			}
		}
	}
	find_agrees_with_member(t, specs[0].reads, specs[0].format, big, []string{"0", "1", "2", "a", "d"}, "twelve pairs")
}

// ---------------------------------------------------------------------------
// Generated-item read & record laws
// ---------------------------------------------------------------------------

// Runs `readers_agree` across `rounds(40)` generated items (all `specs` + 4 mutations against `specs[0]`).
binary_expect_reads_agree_generated :: proc(
	t: ^testing.T, specs: []Binary_Spec, seed: u64, gen: proc() -> []u8, floor: Agreement_Floor,
) {
	a: Agreement
	defer delete(a.shapes)
	state: rand.Default_Random_State
	context.random_generator = seeded(t, &state, seed)
	for _ in 0 ..< rounds(40) {
		src := gen()
		defer delete(src)
		for s in specs {
			readers_agree(t, s.reads, s.format, src, {}, "generated", &a)
		}
		for _ in 0 ..< 4 {
			bad := mutate(src)
			readers_agree(t, specs[0].reads, specs[0].format, bad, {}, "mutated", &a)
		}
		free_all(context.temp_allocator)
	}
	expect_agreement(t, &a, floor)
}

// Runs `records_at_agree` across `rounds(40)` generated items (all `specs` + 4 mutations against `specs[0]`).
binary_expect_records_at_generated :: proc(
	t: ^testing.T, specs: []Binary_Spec, seed: u64, gen: proc() -> []u8, loc := #caller_location,
) {
	state: rand.Default_Random_State
	context.random_generator = seeded(t, &state, seed)
	read := 0
	for _ in 0 ..< rounds(40) {
		src := gen()
		defer delete(src)
		for s in specs {
			read += records_at_agree(t, s.reads, s.format, src, {}, "generated")
		}
		for _ in 0 ..< 4 {
			bad := mutate(src)
			read += records_at_agree(t, specs[0].reads, specs[0].format, bad, {}, "mutated")
		}
		free_all(context.temp_allocator)
	}
	testing.expectf(t, read > 100, "%d containers read", read, loc = loc)
}

// ---------------------------------------------------------------------------
// Binary piece-streaming contract tests
// ---------------------------------------------------------------------------

@(private = "file", rodata) BINARY_P1 := [1]tape.Step{tape.Index(0)}
@(private = "file", rodata) BINARY_P2 := [1]tape.Step{tape.Index(-1)}
@(private = "file", rodata) BINARY_P3 := [2]tape.Step{tape.Index(2), tape.Index(0)}
@(private = "file", rodata) BINARY_P4 := [1]tape.Step{tape.All{}}
@(private = "file", rodata) BINARY_P5 := [1]tape.Step{tape.Name("a")}
@(private = "file", rodata) BINARY_P6 := [2]tape.Step{tape.Name("b"), tape.Name("d")}
@(private = "file", rodata) BINARY_P7 := [2]tape.Step{tape.Name("1"), tape.Name("x")}
@(private = "file", rodata) BINARY_P8 := [2]tape.Step{tape.All{}, tape.Index(-1)}

// Standard probe paths for binary piece-streaming tests.
binary_piece_paths :: proc() -> [9][]tape.Step {
	return {nil, BINARY_P1[:], BINARY_P2[:], BINARY_P3[:], BINARY_P4[:], BINARY_P5[:], BINARY_P6[:], BINARY_P7[:], BINARY_P8[:]}
}

binary_expect_pieces_empty :: proc(t: ^testing.T, specs: []Binary_Spec) {
	for s in specs {
		pieces_agree(t, s.reads, s.format, nil, {}, []int{0}, nil, "empty", framing = .Concatenated)
	}
}

binary_expect_pieces_agree_hex :: proc(t: ^testing.T, specs: []Binary_Spec, hexes: []string) {
	paths := binary_piece_paths()
	options := []tape.Options{{}, {tolerate = {.Invalid_Utf8}}, {budget = {steps = 3}}, {budget = {depth = 2}}, {dups = .First}}
	for h in hexes {
		src := hex(h)
		for s in specs {
			for opts in options {
				if !agree_in_pieces(t, s.reads, s.format, src, opts, paths[:], h) {
					return
				}
			}
		}
	}
}

binary_expect_pieces_agree_generated :: proc(t: ^testing.T, s: Binary_Spec, seed: u64, gen: proc() -> []u8) {
	paths := binary_piece_paths()
	state: rand.Default_Random_State
	context.random_generator = seeded(t, &state, seed)
	for _ in 0 ..< rounds(12) {
		src := gen()
		defer delete(src)
		bad := mutate(src)
		for text in ([2][]u8{src, bad}) {
			step := max(1, len(text) / 24)
			singles := make([dynamic]int, 0, 26, context.temp_allocator)
			for k := 0; k <= len(text); k += step {
				append(&singles, k)
			}
			cuts_list := make([dynamic][]int, 0, len(singles) + 3, context.temp_allocator)
			for i in 0 ..< len(singles) {
				append(&cuts_list, singles[i:i + 1])
			}
			for size in ([]int{1, 3, 16}) {
				append(&cuts_list, cuts_by(len(text), size))
			}
			if !pieces_agree_cuts(t, s.reads, s.format, text, {}, cuts_list[:], paths[:], fmt.tprintf("gen %x", text), framing = .Concatenated, containers = true) {
				return
			}
		}
		free_all(context.temp_allocator)
	}
}

binary_expect_pieces_keep_cut_item :: proc(t: ^testing.T, s: Binary_Spec, src: []u8, cut: int, want_keep: u64, want_key: string, loc := #caller_location) {
	p := tape.Pieces{allocator = context.allocator}
	defer tape.destroy(&p)
	testing.expect_value(t, s.reads.validate(s.format, src[:cut], {pieces = &p}, context.allocator), nil, loc = loc)
	testing.expect(t, p.more, loc = loc)
	testing.expect_value(t, p.at, u64(cut), loc = loc)
	testing.expect_value(t, p.keep, want_keep, loc = loc)
	testing.expect_value(t, len(p.open), 1, loc = loc)
	if len(p.open) == 1 {
		testing.expect_value(t, p.open[0], tape.Step(tape.Name(want_key)), loc = loc)
	}
	p.from, p.last = p.keep, true
	testing.expect_value(t, s.reads.validate(s.format, src[p.keep:], {pieces = &p}, context.allocator), nil, loc = loc)
	testing.expect(t, !p.more, loc = loc)
}

binary_expect_records_pieces_cuts :: proc(t: ^testing.T, specs: []Binary_Spec, texts: [][]u8, max_window := 40) {
	paths := binary_piece_paths()
	d, _ := tape.demand_of(paths[:], allocator = context.temp_allocator)
	options := []tape.Options{{}, {tolerate = {.Invalid_Utf8}}, {budget = {steps = 3}}, {budget = {depth = 2}}}
	for src in texts {
		singles := make([]int, len(src) + 1, context.temp_allocator)
		cuts_list := make([dynamic][]int, 0, len(src) + 1 + max_window, context.temp_allocator)
		for k in 0 ..= len(src) {
			singles[k] = k
			append(&cuts_list, singles[k:k + 1])
		}
		for size in 1 ..= max_window {
			append(&cuts_list, cuts_by(len(src), size))
		}
		for s in specs {
			for opts in options {
				run := Piece_Run{src, s.reads, s.format, opts, nil}
				if !records_pieces_agree_cuts(t, run, cuts_list[:], .Concatenated, paths[:], &d, "sequence") {
					return
				}
			}
		}
	}
}

binary_expect_container_records_pieces :: proc(t: ^testing.T, specs: []Binary_Spec, hexes: []string, ats: [][]tape.Step) {
	paths := binary_piece_paths()
	d, _ := tape.demand_of(paths[:], allocator = context.temp_allocator)
	options := []tape.Options{{}, {tolerate = {.Invalid_Utf8}}, {budget = {steps = 3}}, {budget = {depth = 2}}}
	for h in hexes {
		src := hex(h)
		singles := make([]int, len(src) + 1, context.temp_allocator)
		cuts_list := make([dynamic][]int, 0, len(src) + 1 + 12, context.temp_allocator)
		for k in 0 ..= len(src) {
			singles[k] = k
			append(&cuts_list, singles[k:k + 1])
		}
		for size in 1 ..= 12 {
			append(&cuts_list, cuts_by(len(src), size))
		}
		for s in specs {
			for opts in options {
				run := Piece_Run{src, s.reads, s.format, opts, nil}
				for at in ats {
					for framing in ([]tape.Framing{.Elements, .Members}) {
						if !records_pieces_agree_cuts(t, run, cuts_list[:], framing, paths[:], &d, h, at) {
							return
						}
					}
				}
			}
		}
	}
}

// ---------------------------------------------------------------------------
// Binary record-stream contract tests
// ---------------------------------------------------------------------------

binary_expect_records_refuse_bad_opts :: proc(t: ^testing.T, s: Binary_Spec, src: []u8, loc := #caller_location) {
	out: [1]tape.Record
	r1, err1 := s.reads.records(s.format, src, .Lines, {}, nil, context.allocator)
	testing.expect_value(t, err1, nil, loc = loc)
	if err1 == nil {
		defer tape.destroy_records(r1)
		testing.expect(t, tape.records_validate(r1, out[:]) == 0 && r1.err == tape.Error(tape.Bad_Option{"framing"}), loc = loc)
	}
	r2, err2 := s.reads.records(s.format, src, .Concatenated, {dups = .Refuse}, nil, context.allocator)
	testing.expect_value(t, err2, nil, loc = loc)
	if err2 == nil {
		defer tape.destroy_records(r2)
		answers: [1]tape.Span_Answer
		testing.expect(t, tape.records_find(r2, {}, out[:], answers[:]) == 0 && r2.err == tape.Error(tape.Bad_Option{"dups"}), loc = loc)
	}
}

binary_expect_records_alone :: proc(
	t: ^testing.T, specs: []Binary_Spec, items, elements, members: []u8,
) {
	paths := [][]tape.Step{{}, {tape.Index(0)}, {tape.Index(-1)}, {tape.All{}}, {tape.Name("a")}, {tape.Name("b"), tape.Name("d")}}
	texts := [?]struct {
		src:     []u8,
		framing: tape.Framing,
	}{{items, .Concatenated}, {elements, .Elements}, {members, .Members}}
	for text in texts {
		for s in specs {
			for opts in ([]tape.Options{{}, {tolerate = {.Invalid_Utf8}}, {dups = .First}}) {
				for cuts in ([][]int{nil, {len(text.src) / 2}, {1, 2, 3}, cuts_by(len(text.src), 3), cuts_by(len(text.src), 17)}) {
					run := Piece_Run{text.src, s.reads, s.format, opts, cuts}
					name := fmt.tprintf("%v %s", text.framing, s.format.name)
					if !records_alone_agree(t, run, {framing = text.framing}, paths, name) {
						return
					}
				}
			}
		}
	}
}

binary_expect_records_open_reads :: proc(t: ^testing.T, s: Binary_Spec, src: []u8, want_count: u64, loc := #caller_location) {
	r, err := s.reads.records(s.format, src, .Concatenated, {}, nil, context.allocator)
	testing.expect_value(t, err, nil, loc = loc)
	if err != nil {
		return
	}
	defer tape.destroy_records(r)
	out: [4]tape.Record
	testing.expect_value(t, tape.records_validate(r, out[:]), 0, loc = loc)
	testing.expect_value(t, r.index, want_count, loc = loc)
}

binary_expect_members_key_tolerance :: proc(t: ^testing.T, s: Binary_Spec, src: []u8, loc := #caller_location) {
	r, err := s.reads.records(s.format, src, .Members, {tolerate = {.Invalid_Utf8}}, nil, context.allocator)
	testing.expect_value(t, err, nil, loc = loc)
	if err != nil {
		return
	}
	defer tape.destroy_records(r)
	out: [2]tape.Record
	answers: [2]tape.Span_Answer
	testing.expect_value(t, tape.records_find(r, {}, out[:], answers[:]), 2, loc = loc)
	testing.expect_value(t, r.err, nil, loc = loc)
	testing.expect(t, answers[0].tolerated && !answers[1].tolerated, loc = loc)
}

binary_expect_long_path_records :: proc(t: ^testing.T, s: Binary_Spec, src: []u8, path: []tape.Step, loc := #caller_location) {
	got := read_binary_records(t, s.reads, s.format, src, .Elements, at = path, loc = loc)
	testing.expectf(t, len(got.spans) == 3 && got.spans[0] == {u64(len(src)) - 3, u64(len(src)) - 2} && got.err == nil, "%v", got, loc = loc)
	singles := make([]int, len(src) - 1, context.temp_allocator)
	cuts_list := make([][]int, len(src) - 1, context.temp_allocator)
	for cut in 1 ..< len(src) {
		singles[cut - 1] = cut
		cuts_list[cut - 1] = singles[cut - 1:cut]
	}
	run := Piece_Run{src, s.reads, s.format, {}, nil}
	records_pieces_agree_cuts(t, run, cuts_list, .Elements, nil, nil, "long path", path)
}
