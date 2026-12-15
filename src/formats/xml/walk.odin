package xml

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// XML's walk: each grammar state is a procedure that tail-calls the next with `#must_tail`. A state reads the first
// byte of its construct and branches on it. Runs of characters (text.odin), names (name.odin) and the prolog and
// epilog (framing.odin) are read by leaf procedures.

// The kernel tier the states are built for, the lowest: `V2` on x86-64, `Base` elsewhere.
@(private)
STATE_TIER :: kernel.Tier(0)

@(private)
STATE_FEATURES :: kernel.FEATURES[STATE_TIER]

// Stack headroom probed on each XML read entry (frames: 512 * 24 B = 12 KiB, plus builder/scanner stack frames).
@(private)
READ_STACK :: 48 * 1024

// Open elements a read keeps in its frame. A deeper text moves them to memory from the read's allocator, so a
// `validate` within this depth allocates nothing past what a DTD or a namespace declaration needs.
@(private)
WALK_LEVELS :: 512

// The most frames a walk holds, whose bytes an `int` counts.
@(private)
MAX_LEVELS :: u64(max(int) / size_of(Frame))

// An open element. `tag` is its start tag's `<`, and its name follows it. `text_lo` is where the text run that has not
// been given yet starts: past the start tag, or past the child that last closed.
@(private)
Frame :: struct {
	tag:     [^]u8,
	text_lo: u64,
	tag_n:   u32,
	name_n:  u16,
	flags:   Frame_Flags,
}

@(private)
Frame_Flag :: enum u8 {
	Object, // the element's `Object` token is given: it has a child element
	Seen, // the run holds a character that is no markup whitespace, so it is text
	Decode, // the run holds a reference, CDATA, a comment, a processing instruction or a CR
	Prev, // a child element or text member ended before this point
	Held, // a comment or instruction stands before the first child, and the next child or the end tag gives its role
	Chars, // the run holds a character, white space included, so its text is not empty
	Dtd, // the run refers to an entity the DTD declares, which its decode reads the DTD for
}

@(private)
Frame_Flags :: bit_set[Frame_Flag; u16]

#assert(size_of(Frame) == 24)

// The attribute names of a tag that `attr_repeats` compares without a table.
@(private)
ATTR_SLOTS :: 16

@(private)
Name_Ref :: struct {
	p: [^]u8,
	n: u64,
}

// The allocator a walk takes memory from past its frame, the read's or a decode's, and the context its calls run in,
// the default context for a nil `ctx`. An allocator with no procedure refuses every block.
@(private)
Grab :: struct {
	allocator: runtime.Allocator,
	ctx:       ^runtime.Context,
}

// `size` bytes from `g`, zeroed when `zero`, nil when memory is refused.
@(private, cold)
grab :: proc "contextless" (g: Grab, size: int, zero := false) -> rawptr {
	context = g.ctx^ if g.ctx != nil else runtime.default_context()
	if g.allocator.procedure == nil {
		return nil
	}
	b: []u8
	err: runtime.Allocator_Error
	if zero {
		b, err = runtime.mem_alloc(size, 16, g.allocator)
	} else {
		b, err = runtime.mem_alloc_non_zeroed(size, 16, g.allocator)
	}
	return raw_data(b) if err == nil else nil
}

// The block `p` of `old` bytes from `g` moved to one of `size`, nil when memory is refused, which leaves `p` as it was.
@(private, cold)
regrab :: proc "contextless" (g: Grab, p: rawptr, old, size: int) -> rawptr {
	context = g.ctx^ if g.ctx != nil else runtime.default_context()
	if g.allocator.procedure == nil {
		return nil
	}
	b, err := runtime.non_zero_mem_resize(p, old, size, 16, g.allocator)
	return raw_data(b) if err == nil else nil
}

// Frees the block `p` of `size` bytes from `g`. A nil `p` or a `size` of 0 is no block, as `grab` gives none.
@(private, cold)
ungrab :: proc "contextless" (g: Grab, p: rawptr, size: int) {
	if p == nil || size == 0 {
		return
	}
	context = g.ctx^ if g.ctx != nil else runtime.default_context()
	runtime.mem_free_with_size(p, size, g.allocator)
}

// The state a walk carries besides its registers. A walk with `LAX` counts `Budget.steps`, which one without never
// does. `stack[i]` is the frame of the element with `i` open elements around it, and `depth` frames are held, so no
// frame is read before it is written. Its levels are those `hook.deepen` grows.
@(private)
Walk :: struct($H: typeid, $LAX: bool) {
	base:       [^]u8,
	hooks:      ^H,
	stack:      [^]Frame,
	regs:       ^hook.Regs, // the hook's registers where the walk ended
	// With `LAX`, where a walk that goes on later pauses (pieces and member records), nil for a walk that never does.
	pause:      ^Pause,
	// The address one past the hook's room for nodes, for a hook with `.Rooms`.
	rooms:      uintptr,
	depth:      u64, // frames `stack` and the hook hold
	room:       u64, // frames `stack` holds
	limit:      u64, // `Budget.depth`
	opened:     u64, // the hook's open containers when the walk started
	// With `.Skips`, the open count of the element whose `Object` a `Skip` hid, 0 for none. While it is set no token
	// reaches the hook. The document's is the most a `u64` holds, as is any after `Rest`.
	mute:       u64,
	// With `.Skips`, the hook skipped the member whose key it was given last, so the walk gives the facts before its
	// value and not the value.
	skip_value: bool,
	// With `.Skips`, the element `mute` names is the value of a member skipped at its key, so its `End` is not given.
	mute_end:   bool,
	// With `.Keeps`, the open count of the element whose `Object` the hook keeps through its inner hook, 0 for none.
	keep:       u64,
	// One more than the containers the walk may still open within `Budget.steps`, 0 once it opened one past it.
	steps:      u64,
	// The names of the tag being read, in `names` up to `ATTR_SLOTS` and then in the `table` out of line.
	names:      [ATTR_SLOTS]Name_Ref,
	table:      [^]Name_Ref,
	table_cap:  u64, // the names `table` has room for
	nattr:      u64,
	// The namespace declarations in scope: `ns[:ns_len]` in open order, from the walk's allocator and freed with it.
	ns:         [^]Ns_Entry,
	ns_len:     u32,
	ns_cap:     u32,
	// The DTD the text declares, nil for none, and the run `st_halt` acts on.
	dtd:        ^Dtd,
	// Copy of the DTD internal subset when a piece window has released it, nil otherwise.
	subset:     [^]u8,
	halt:       Run,
	expansion:  u64, // `Budget.expansion`
	allocator:  runtime.Allocator, // what `stack` grows in past the frame's levels
	ctx:        ^runtime.Context, // the caller's, for the calls of `allocator`
	tier:       kernel.Tier,
	// Whether the tag being read has a name with a colon or a declaration, so its names are judged at its end.
	tag_ns:     bool,
	// Whether the DTD declares attribute defaults, so each tag is checked for them at its end.
	tag_dtd:    bool,
	// Whether the DTD declares an attribute of a type other than `CDATA`, so each attribute's reader reads the DTD.
	attr_dtd:   bool,
	owned:      bool, // `stack` is the allocator's
	unread:     bool, // `.Unread_Entity` is tolerated
	infer:      bool, // `Xml_Options.infer`
	keep_stubs: bool, // the keep is `Keep_Stubs`
	tolerated:  bool, // the walk read a reference to an entity whose text is not read
	// The walk reads the prolog only, to the DTD, as the decode of a node of no document does.
	dtd_only:   bool,
	// Walking a markup entity literal inside `subset` rather than `base`.
	in_subset:      bool,
	// Walking a respelled markup entity replacement text inside `dtd.bytes` rather than `base`.
	in_stored:      bool,
	// The XML declaration named a single-byte encoding (`US-ASCII`, `ISO-8859-1`, `windows-1252`) without transcoding, so every byte must be ASCII.
	ascii_encoding:    bool,
	// The XML declaration named a transcoded non-UTF-8 encoding (`ISO-8859-1`, `windows-1252`, `UTF-16`, `UTF-32`) in UTF-8 bytes.
	declared_encoding: bool,
	// Caller already transcoded the input from its declared non-UTF-8 encoding into UTF-8 (`Xml_Options.transcoded`).
	transcoded:        bool,
	// The XML declaration said `version="1.1"`.
	xml_11:            bool,
	// The XML declaration said `standalone="yes"`.
	standalone:        bool,
	// Keyed hash seed from `tape.Options.seed` for attribute-name and DTD lookup tables.
	seed:              u64,
}


// The result of walking the document of `src` from `lo` for hook `h` from its registers `regs`, within `limit` element levels and
// the count `steps` of containers, with the walk's frames in `allocator` past its own, called in context `ctx`, and
// whether it read a reference to an entity whose text is not read. A hook with `.Walk` is given the walk. Its offset is
// where the text ends, unless the walk stopped or faulted.
@(private)
walk_document :: #force_inline proc "contextless" (src: []u8, lo: u64, $LAX: bool, opts: tape.Options, limit, steps: u64, h: ^$H, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (hook.Walk_Result, bool) {
	hook.check(H)
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	// `= ---` leaves the array unwritten. Every frame is written before it is read.
	stack: [WALK_LEVELS]Frame = ---
	w: Walk(H, LAX)
	walk_init(&w, opts, limit, steps, raw_data(stack[:]))
	walk_bind(&w, raw_data(src), h, regs, ctx)
	w.opened, w.allocator = regs.c, allocator
	w.depth = hook.held_depth(h, regs, min(w.limit, WALK_LEVELS))
	when .Walk in C {
		h.walk = &w
	}
	r := prolog(&w, src, lo, regs.a, regs.b, regs.c, on)
	when .Walk in C {
		h.walk = nil
	}
	return hook.steps_result(hook.Walk_Result(walk_end(&w, r)), w.steps), w.tolerated
}

// Readies walk `w` for a text read under `opts`, to `limit` levels and with `steps` as `steps_of` counts them, its
// levels in `stack` while its frame holds them. The calls that read the text bind it.
@(private)
walk_init :: proc "contextless" (w: ^Walk($H, $LAX), opts: tape.Options, limit, steps: u64, stack: [^]Frame = nil) {
	x, _ := opts.format.(tape.Xml_Options)
	w^ = {
		stack      = stack,
		room       = WALK_LEVELS,
		limit      = min(limit, MAX_LEVELS),
		steps      = steps,
		expansion  = opts.budget.expansion,
		tier       = kernel.tier(),
		unread     = .Unread_Entity in opts.tolerate,
		infer      = x.infer,
		transcoded = x.transcoded,
		seed       = opts.seed,
	}
}

// Gives walk `w`, kept past the call that reads it, what that call lends it: the text's base, the hook with its
// registers, and the context its allocator is called in. The call takes them back before it returns.
@(private)
walk_bind :: #force_inline proc "contextless" (w: ^Walk($H, $LAX), base: [^]u8, h: ^H, regs: ^hook.Regs, ctx: ^runtime.Context) {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	w.base, w.hooks, w.regs, w.ctx = base, h, regs, ctx
	when .Rooms in C {
		w.rooms = hook.rooms_end(h)
	}
}

// Frees what walk `w` holds and returns its result `r`, the fault of a reference whose replacement text the text ends
// inside for a text that ends there.
@(private)
walk_end :: proc "contextless" (w: ^Walk($H, $LAX), r: u64) -> u64 {
	r := r
	if w.dtd != nil {
		w.tolerated ||= w.dtd.took
		r = dtd_end(w, r)
	}
	if w.owned {
		hook.levels_free(w)
	}
	table_free(w)
	if w.ns != nil {
		ns_release(w, w.ns[:w.ns_len])
		ungrab(walk_grab(w), w.ns, int(w.ns_cap) * size_of(Ns_Entry))
	}
	return r
}

// Enters a `"preserve/none"` walk state. On arm64, a `"preserve/none"` state may clobber `x19`, which LLVM uses as the
// base/fake-stack register in ASan frames. Since Odin does not propagate `@(no_sanitize_address)` to polymorphic
// instantiations, ASan builds route entry through a non-polymorphic unsanitized bridge (`call_state`).
when kernel.ASAN {
	@(private)
	State_Entry :: #type proc "preserve/none" (p, end: [^]u8, d: u64, w: rawptr, s0, s1, s2: u64) -> u64

	@(private, no_sanitize_address)
	call_state :: #force_no_inline proc "contextless" (fn: State_Entry, p, end: [^]u8, d: u64, w: rawptr, s0, s1, s2: u64) -> u64 {
		return fn(p, end, d, w, s0, s1, s2)
	}
}

@(private)
Entry_State :: enum u8 { Start, Content, Member, Epilog }

@(private)
enter_state :: #force_inline proc "contextless" ($TARGET: Entry_State, p, end: [^]u8, d: u64, w: ^Walk($H, $LAX), s0, s1, s2: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> u64 {
	dispatch :: #force_inline proc "contextless" (p, end: [^]u8, d: u64, w: ^Walk(H, LAX), s0, s1, s2: u64) -> u64 {
		when TARGET == .Start   { return st_start(p, end, d, w, s0, s1, s2, on) }
		when TARGET == .Content { return st_content(p, end, d, w, s0, s1, s2, on) }
		when TARGET == .Member  { return st_member(p, end, d, w, s0, s1, s2, on) }
		return st_epilog(p, end, d, w, s0, s1, s2, on)
	}
	when kernel.ASAN {
		thunk :: proc "preserve/none" (p, end: [^]u8, d: u64, w: rawptr, s0, s1, s2: u64) -> u64 {
			return dispatch(p, end, d, (^Walk(H, LAX))(w), s0, s1, s2)
		}
		return call_state(thunk, p, end, d, w, s0, s1, s2)
	} else {
		return dispatch(p, end, d, w, s0, s1, s2)
	}
}

// The allocator walk `w` takes memory from past its frame.
@(private)
walk_grab :: #force_inline proc "contextless" (w: ^Walk($H, $LAX)) -> Grab {
	return {w.allocator, w.ctx}
}

// Frees the table of a tag's attribute names, nil for none.
@(private, cold)
table_free :: proc "contextless" (w: ^Walk($H, $LAX)) {
	ungrab(walk_grab(w), w.table, int(w.table_cap) * size_of(Name_Ref))
	w.table, w.table_cap = nil, 0
}

@(private)
at :: #force_inline proc "contextless" (w: ^Walk($H, $LAX), p: [^]u8) -> u64 {
	if intrinsics.expect(w.in_stored, false) {
		return w.dtd.stored_base + u64(intrinsics.ptr_sub(p, raw_data(w.dtd.bytes)))
	}
	when LAX {
		if w.in_subset {
			return u64(intrinsics.ptr_sub(p, w.subset)) + w.dtd.subset_lo
		}
	}
	return u64(intrinsics.ptr_sub(p, w.base))
}

@(private)
ptr_at :: #force_inline proc "contextless" (w: ^Walk($H, $LAX), lo: u64) -> [^]u8 {
	if intrinsics.expect(w.in_stored, false) {
		return raw_data(w.dtd.bytes)[lo - w.dtd.stored_base:]
	}
	when LAX {
		if w.in_subset {
			return w.subset[lo - w.dtd.subset_lo:]
		}
	}
	return w.base[lo:]
}

// A walk's result in one word, as `hook.Walk_Result` packs it: the offset, the detail and a fault kind or an outcome.
@(private)
fault_at :: #force_inline proc "contextless" (pos: u64, kind: tape.Fault_Kind, detail: u8 = 0) -> u64 {
	return pos << 16 | u64(detail) << 8 | u64(kind)
}

// The outcomes past the fault kinds that the walk's leaves return as a kind.
@(private)
TOO_DEEP :: tape.Fault_Kind(hook.WALK_TOO_DEEP)
@(private)
NO_MEMORY :: tape.Fault_Kind(hook.WALK_NO_MEMORY)
@(private)
EXPANSION :: tape.Fault_Kind(hook.WALK_EXPANSION)

@(private)
fault :: #force_inline proc "contextless" (w: ^Walk($H, $LAX), hs: hook.Regs, p: [^]u8, kind: tape.Fault_Kind, detail := Detail.None) -> u64 {
	w.regs^ = hs
	return fault_at(at(w, p), kind, u8(detail))
}

// The result for a hook that stopped the walk at the token ending at `p`.
@(private)
stopped :: #force_inline proc "contextless" (w: ^Walk($H, $LAX), hs: hook.Regs, p: [^]u8) -> u64 {
	w.regs^ = hs
	return fault_at(at(w, p), tape.Fault_Kind(hook.WALK_STOPPED))
}

// The fault for a run that `run` or `name_end` refused.
@(private, cold)
run_fault :: #force_no_inline proc "contextless" (w: ^Walk($H, $LAX), hs: hook.Regs, r: Run) -> u64 {
	return fault(w, hs, r.q, r.kind, r.detail)
}

// Fault for a name that `name_end` refused at `q` where the name was due.
@(private, cold)
name_fault :: #force_no_inline proc "contextless" (w: ^Walk($H, $LAX), hs: hook.Regs, q, end: [^]u8, f: Name_Fault, detail: Detail) -> u64 {
	switch f {
	case .Truncated:
		return fault(w, hs, end, .Truncated)
	case .Bad_Utf8:
		return fault(w, hs, q, .Bad_Char, .Invalid_Utf8)
	case .Not_Name, .None:
	}
	return fault(w, hs, q, .Bad_Char, detail)
}

// The fault of an element opened at `p` past the depth the walk holds, `.None` once the frames and the hook's levels
// hold twice the levels, up to the limit. An element under `d` others is read with the hook's levels when the walk
// started and `d` elements open in the hook.
@(private)
deepen :: #force_inline proc "contextless" (w: ^Walk($H, $LAX), hs: ^hook.Regs, p: [^]u8) -> tape.Fault_Kind {
	return tape.Fault_Kind(hook.deepen(w, hs, int(w.opened), at(w, p)))
}

// Whether `[p, q)` holds a CR.
@(private)
has_cr :: #force_inline proc "contextless" (p, q: [^]u8) -> bool #no_bounds_check {
	for x := p; x < q; x = x[1:] {
		if x[0] == '\r' {
			return true
		}
	}
	return false
}

