// Shared markup navigation, attribute reading, and walk token-logging helpers for format test suites.
package testkit

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// An element's decoded attribute name and value.
Attribute :: struct {
	name, value: string,
}

// Decoded attributes of the element at node `at` of `doc`, in the temporary allocator.
attributes_of :: proc(doc: ^tape.Document, at: tape.Node_Index) -> []Attribute {
	out := make([dynamic]Attribute, context.temp_allocator)
	for f in tape.facts_of(doc, at) {
		if f.kind == .Attribute {
			name, value := tape.attribute(doc, f)
			append(&out, Attribute{token_text(doc, name), token_text(doc, value)})
		}
	}
	return out[:]
}

// Decoded value of the attribute named `name` on node `at` of `doc`.
attribute_value :: proc(doc: ^tape.Document, at: tape.Node_Index, name: string) -> (value: string, found: bool) {
	for a in attributes_of(doc, at) {
		if a.name == name {
			return a.value, true
		}
	}
	return "", false
}

// The node reached from the root by `path` of member names under `dups`.
member_at :: proc(doc: ^tape.Document, path: []string, dups := tape.Duplicates.Default) -> (at: tape.Node_Index, found: bool) {
	at = tape.ROOT
	r := tape.Reader{doc = doc}
	for name in path {
		p: tape.Presence
		at, p = tape.member(r, at, name, dups)
		if p != .Found {
			return tape.NO_NODE, false
		}
	}
	return at, true
}

// The decoded text and kind of the node `path` reaches, or `("", .Null)` when missing.
text_at :: proc(doc: ^tape.Document, path: ..string) -> (string, tape.Kind) {
	at, found := member_at(doc, path)
	if !found {
		return "", .Null
	}
	return scalar_text(doc, at), doc.nodes[at].kind
}

// Formatting dialect for `Token_Log`.
Token_Log_Mode :: enum u8 {
	Markup, // XML / HTML: marks `.Value` tokens with `SPELLING_DECODE` using `*`, omits empty spans.
	Toml,   // TOML: marks inline (`~`) and dotted (`.`) container styles, prints `Role:span` / `Kind:span`.
	Yaml,   // YAML: marks scalars with `SPELLING_QUOTED` using `*`, prints `Role:span` / `Kind*:span`.
}

// A hook that logs a walk's tokens as one space-separated line, skipping the container whose key is `skip` and
// stopping after `stop` tokens (0 for never).
Token_Log :: struct {
	text:     []u8,
	out:      strings.Builder,
	skip:     string,
	stop:     int,
	tokens:   int,
	last:     string,
	skipping: bool,
	mode:     Token_Log_Mode,
	ctx:      runtime.Context,
	protocol: hook.Protocol(hook.Capabilities{.Skips}, hook.Unused, hook.Unused, hook.Unused),
}

@(private = "file", rodata)
TOKEN_LOG_ROLE_NAMES := [tape.Role]string{
	.Value            = "",
	.Key              = "Key:",
	.Comment          = "Comment:",
	.Comment_Inline   = "Inline:",
	.Comment_Foot     = "Foot:",
	.Tag              = "Tag:",
	.Tag_Number       = "Tag_Number:",
	.Anchor           = "Anchor:",
	.Alias            = "Alias:",
	.Instruction      = "Instruction:",
	.Instruction_Foot = "Instruction_Foot:",
	.Doctype          = "Doctype:",
	.Directive        = "Directive:",
	.Attribute        = "Attribute:",
	.Namespace        = "Namespace:",
}

log_token :: proc "contextless" (h: ^Token_Log, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	context = h.ctx if h.ctx.allocator.procedure != nil else runtime.default_context()
	span := string(h.text[t.lo:][:t.n])
	if h.mode == .Markup {
		name: string
		switch t.role {
		case .Value:
			name = fmt.tprint(t.kind)
		case .Key:
			name = "Key"
		case .Comment:
			name = "Comment"
		case .Comment_Inline:
			name = "Inline"
		case .Comment_Foot:
			name = "Foot"
		case .Instruction, .Instruction_Foot, .Doctype, .Directive, .Attribute, .Tag, .Tag_Number, .Anchor, .Alias, .Namespace:
			name = fmt.tprint(t.role)
		}
		if t.spelling & tape.SPELLING_DECODE != 0 && t.role == .Value {
			name = fmt.tprintf("%s*", name)
		}
		if span != "" {
			fmt.sbprintf(&h.out, "%s:%s ", name, span)
		} else {
			fmt.sbprintf(&h.out, "%s ", name)
		}
		h.tokens += 1
		if h.stop != 0 && h.tokens >= h.stop {
			return s, .Stop
		}
		if t.role == .Key {
			h.last = span
		}
		if t.role == .Value && t.kind >= .Array && t.kind != .End && h.skip != "" && h.last == h.skip {
			h.last = ""
			return s, .Skip
		}
		return s, .Next
	}
	if h.out.buf != nil && len(h.out.buf) > 0 {
		strings.write_byte(&h.out, ' ')
	}
	h.tokens += 1
	switch {
	case t.role != .Value:
		fmt.sbprintf(&h.out, "%s%s", TOKEN_LOG_ROLE_NAMES[t.role], span)
	case t.kind > .Plain:
		fmt.sbprintf(&h.out, "%v", t.kind)
		if h.mode == .Toml && t.kind != .End {
			switch (t.spelling & tape.CONTAINER_STYLE) >> 13 {
			case 1:
				strings.write_string(&h.out, "~")
			case 2:
				strings.write_string(&h.out, ".")
			}
		}
	case:
		star := "*" if h.mode == .Yaml && t.spelling & tape.SPELLING_QUOTED != 0 else ""
		fmt.sbprintf(&h.out, "%v%s:%s", t.kind, star, span)
	}
	a := hook.Action.Next
	if h.skipping && t.kind > .Plain && t.kind != .End {
		h.skipping, a = false, .Skip
	}
	if t.role == .Key && span == h.skip && h.skip != "" {
		h.skipping = true
	}
	if h.stop != 0 && h.tokens == h.stop {
		a = .Stop
	}
	return s, a
}

// Builds a `Token_Log` backed by the temporary allocator for walking `text` in `mode`.
token_log_make :: proc(text: string, mode: Token_Log_Mode, skip := "", stop := 0) -> Token_Log {
	return Token_Log {
		text = transmute([]u8)text,
		out  = strings.builder_make(context.temp_allocator),
		skip = skip,
		stop = stop,
		mode = mode,
		ctx  = context,
	}
}

// Formats a `validate` error as `code@at` for a fault, or `code` ("" when nil), in the temporary allocator.
refusal_code :: proc(err: tape.Error) -> string {
	if f, ok := err.(tape.Fault); ok {
		return fmt.tprintf("%s@%d", code_of(err), f.at)
	}
	return code_of(err)
}

// Validates `text` with `reads`/`f` and returns its refusal as `code@at` (or "" when accepted).
refusal_of :: proc(reads: ^tape.Reads, f: ^tape.Format, text: string, opts := tape.Options{}) -> string {
	return refusal_code(reads.validate(f, transmute([]u8)text, opts, context.allocator))
}

// Builds `text` with `reads`/`f` into the temporary allocator, reporting any error at `loc`.
built_temp :: proc(t: ^testing.T, reads: ^tape.Reads, f: ^tape.Format, text: string, opts := tape.Options{}, loc := #caller_location) -> (doc: tape.Document, ok: bool) {
	d, err := reads.build(f, transmute([]u8)text, opts, context.temp_allocator)
	testing.expectf(t, err == nil, "%v", err, loc = loc)
	return d, err == nil
}

// Reports `err` at `loc` when non-nil and returns `err == nil`.
expect_nil :: proc(t: ^testing.T, err: tape.Error, loc := #caller_location) -> bool {
	return testing.expectf(t, err == nil, "error %v", err, loc = loc)
}

// Verifies `.Concatenated` record framing over a whole markup text: `records_validate`, `records_find` matching
// `reads.find`, and `records_scan` returning `want_text` at `path`.
markup_expect_every_record_form :: proc(
	t: ^testing.T,
	reads: ^tape.Reads,
	f: ^tape.Format,
	src: []u8,
	path: []tape.Step,
	want_text: string,
	loc := #caller_location,
) {
	out: [2]tape.Record
	r, rerr := reads.records(f, src, .Concatenated, {}, nil, context.allocator)
	testing.expect_value(t, rerr, nil, loc = loc)
	if rerr != nil {
		return
	}
	defer tape.destroy_records(r)
	testing.expect_value(t, tape.records_validate(r, out[:]), 0, loc = loc)
	testing.expect_value(t, r.index, 1, loc = loc)
	testing.expect_value(t, r.err, nil, loc = loc)

	fr, ferr := reads.records(f, src, .Concatenated, {}, nil, context.allocator)
	testing.expect_value(t, ferr, nil, loc = loc)
	defer tape.destroy_records(fr)
	testing.expect_value(t, tape.records_next(fr, out[:]), 1, loc = loc)
	testing.expect_value(t, out[0].err, nil, loc = loc)
	testing.expect_value(t, out[0].lo, 0, loc = loc)
	testing.expect_value(t, out[0].hi, u64(len(src)), loc = loc)

	demand, _ := tape.demand_of([][]tape.Step{path}, allocator = context.temp_allocator)
	sr, serr := reads.records(f, src, .Concatenated, {}, nil, context.allocator)
	testing.expect_value(t, serr, nil, loc = loc)
	defer tape.destroy_records(sr)
	docs: [2]tape.Document
	testing.expect_value(t, tape.records_scan(sr, &demand, out[:], docs[:], {}, context.temp_allocator), 1, loc = loc)
	at, p, _ := tape.answer({doc = &docs[0]}, 0, 0)
	testing.expect_value(t, p, tape.Presence.Found, loc = loc)
	testing.expect_value(t, scalar_text(&docs[0], at), want_text, loc = loc)
	testing.expect_value(t, sr.err, nil, loc = loc)
}

// Configuration for `markup_expect_record_rest_of_input`.
Markup_Rest_Case :: struct {
	reads:           ^tape.Reads,
	doc_format:      ^tape.Format,
	pos_format:      ^tape.Format,
	pos_src:         []u8,
	pos_offset:      u64,
	pos_path:        []tape.Step,
	pos_want_text:   string, // optional: checked when non-empty
	bad_src:         []u8,
	bad_code:        string,
	bad_at:          u64,
	big_src:         []u8,
}

// Verifies empty input has 0 records, mid-stream `r.pos` frames the tail, faulty text reports fault at its byte,
// and a large document validates as a single record.
markup_expect_record_rest_of_input :: proc(t: ^testing.T, c: Markup_Rest_Case, loc := #caller_location) {
	out: [2]tape.Record
	empty, eerr := c.reads.records(c.doc_format, nil, .Concatenated, {}, nil, context.allocator)
	testing.expect_value(t, eerr, nil, loc = loc)
	defer tape.destroy_records(empty)
	testing.expect_value(t, tape.records_validate(empty, out[:]), 0, loc = loc)
	testing.expect_value(t, empty.index, 0, loc = loc)
	testing.expect_value(t, empty.err, nil, loc = loc)

	pos_fmt := c.pos_format if c.pos_format != nil else c.doc_format
	r, rerr := c.reads.records(pos_fmt, c.pos_src, .Concatenated, {}, nil, context.allocator)
	testing.expect_value(t, rerr, nil, loc = loc)
	defer tape.destroy_records(r)
	r.pos = c.pos_offset
	if len(c.pos_want_text) > 0 {
		dem, _ := tape.demand_of([][]tape.Step{c.pos_path}, allocator = context.temp_allocator)
		docs: [2]tape.Document
		testing.expect_value(t, tape.records_scan(r, &dem, out[:], docs[:], {}, context.temp_allocator), 1, loc = loc)
		testing.expect_value(t, out[0].lo, c.pos_offset, loc = loc)
		testing.expect_value(t, out[0].hi, u64(len(c.pos_src)), loc = loc)
		testing.expect_value(t, out[0].err, nil, loc = loc)
		at, p, _ := tape.answer({doc = &docs[0]}, 0, 0)
		testing.expect_value(t, p, tape.Presence.Found, loc = loc)
		testing.expect_value(t, scalar_text(&docs[0], at), c.pos_want_text, loc = loc)
	} else {
		testing.expect_value(t, tape.records_next(r, out[:]), 1, loc = loc)
		testing.expect_value(t, out[0].lo, c.pos_offset, loc = loc)
		testing.expect_value(t, out[0].hi, u64(len(c.pos_src)), loc = loc)
		testing.expect_value(t, out[0].err, nil, loc = loc)
	}

	b, berr := c.reads.records(c.doc_format, c.bad_src, .Concatenated, {}, nil, context.allocator)
	testing.expect_value(t, berr, nil, loc = loc)
	defer tape.destroy_records(b)
	testing.expect_value(t, tape.records_validate(b, out[:]), 1, loc = loc)
	f, faulted := out[0].err.(tape.Fault)
	testing.expect_value(t, faulted, true, loc = loc)
	testing.expect_value(t, code_of(out[0].err), c.bad_code, loc = loc)
	testing.expect_value(t, f.at, c.bad_at, loc = loc)

	w, werr := c.reads.records(c.doc_format, c.big_src, .Concatenated, {}, nil, context.allocator)
	testing.expect_value(t, werr, nil, loc = loc)
	defer tape.destroy_records(w)
	testing.expect_value(t, tape.records_validate(w, out[:]), 0, loc = loc)
	testing.expect_value(t, w.index, 1, loc = loc)
	testing.expect_value(t, w.err, nil, loc = loc)
}

// Verifies unsupported record framings, bad `.Members` paths, and path on `.Concatenated` fail with `Bad_Option`.
markup_expect_records_bad_options :: proc(
	t: ^testing.T,
	reads: ^tape.Reads,
	doc_fmt: ^tape.Format,
	members_fmt: ^tape.Format,
	src: []u8,
	bad_framings: []tape.Framing,
	bad_member_paths: [][]tape.Step,
	loc := #caller_location,
) {
	out: [1]tape.Record
	check_bad :: proc(t: ^testing.T, reads: ^tape.Reads, f: ^tape.Format, src: []u8, framing: tape.Framing, opts: tape.Options, path: []tape.Step, want_opt: string, loc: runtime.Source_Code_Location) {
		r, err := reads.records(f, src, framing, opts, path, context.allocator)
		testing.expect_value(t, err, nil, loc = loc)
		if err != nil {
			return
		}
		defer tape.destroy_records(r)
		out: [1]tape.Record
		testing.expect(t, tape.records_validate(r, out[:]) == 0 && r.err == tape.Error(tape.Bad_Option{want_opt}), loc = loc)
	}
	_ = out
	for framing in bad_framings {
		check_bad(t, reads, doc_fmt, src, framing, {}, nil, "framing", loc)
	}
	for path in bad_member_paths {
		check_bad(t, reads, members_fmt, src, .Members, {}, path, "path", loc)
	}
	check_bad(t, reads, members_fmt, src, .Concatenated, {}, {tape.Name("a")}, "path", loc)
}

// Formats `.Members` records of markup `src` as `<lo>-<hi> <key> <doc><err>` lines plus `end <err>`.
markup_member_lines :: proc(reads: ^tape.Reads, f: ^tape.Format, src: string, opts := tape.Options{}, path: []tape.Step = nil) -> string {
	b := strings.builder_make(context.temp_allocator)
	whole, _ := tape.demand_of([][]tape.Step{{}}, nil, nil, true, context.temp_allocator)
	r, err := reads.records(f, transmute([]u8)src, .Members, opts, path, context.allocator)
	if err != nil {
		fmt.sbprintf(&b, "end %s", code_of(err))
		return strings.to_string(b)
	}
	defer tape.destroy_records(r)
	out: [2]tape.Record
	docs: [2]tape.Document
	for {
		n := tape.records_scan(r, &whole, out[:], docs[:], {}, context.temp_allocator)
		for rec, k in out[:n] {
			key := "#text" if rec.key.n == 0 else src[rec.key.lo:][:rec.key.n]
			fmt.sbprintf(&b, "%d-%d %s %s%s\n", rec.lo, rec.hi, key, render_doc(&docs[k]), code_of(rec.err))
		}
		if n < len(out) {
			break
		}
	}
	fmt.sbprintf(&b, "end %s", code_of(r.err))
	return strings.to_string(b)
}
