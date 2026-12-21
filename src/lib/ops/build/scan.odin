package build

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Compact typed dynamic list for `Scanner`'s internal scratch buffers, sharing `Scanner.scratch` as its allocator.
@(private)
Scan_List :: struct($T: typeid) {
	data: [^]T,
	len:  u32,
	cap:  u32,
}

@(private = "file")
Scan_Raw_List :: struct {
	data: rawptr,
	len:  u32,
	cap:  u32,
}

#assert(size_of(Scan_List(u32)) == size_of(Scan_Raw_List))
#assert(offset_of(Scan_List(u32), data) == offset_of(Scan_Raw_List, data))
#assert(offset_of(Scan_List(u32), len) == offset_of(Scan_Raw_List, len))
#assert(offset_of(Scan_List(u32), cap) == offset_of(Scan_Raw_List, cap))

@(private)
Scan_Flag :: enum u8 {
	By_Place,  // an `Index`, `Slice`, or limited `All` picked the coming value, so it keeps a `Scan_Kept`
	Forced,    // the coming value is element `forced_at` of its array, read again with its picks made
	Replaying, // inside a `rewalk`, where every array keeps the elements its negative indexes may take
	Rewalks,   // the format has `.Rewalk`, so an array whose elements only steps from the end take replays
	Stop,      // `stop_early`
	Stopped,   // stopped early once every path settled
	// Under `stop_early`, or a limit on a path or a step, the scan tracks its settled paths. Once all are, `stop_early`
	// ends the walk, and otherwise the scan keeps nothing more while the walk judges the rest of the text. A scan of
	// facts takes every token, as the comments past the last settled value may be a kept node's.
	Settles,
	// Set for a scan of a text in pieces, which copies the bytes it keeps out of each window into `held`/`bytes`.
	Holds,
}

@(private)
Scan_Flags :: bit_set[Scan_Flag; u8]

// The hook of a scan: a `Builder` that keeps only what the paths of a demand reach. Its registers are the builder's.
// A container on the paths has a frame, which holds the demand nodes live in it. A value a path ends at is kept as its
// grain says (whole, as its keys and count, or as its node), and its steps are still followed when longer paths go on
// inside it.
//
// Hot per-token fields (`frames`, `picks`, `key_text`, `demand`, `has_key`, `flags`, `end_of`, `facts`, `key_skips`,
// `dups`, `alike`, `scattered`) sit in Cache Line 0 (`0..63` on 64-bit), followed by match/leaf/reopen/record fields in
// Cache Lines 1–2 (`64..191`), with `b: Builder` 64-byte aligned at offset `192`.
Scanner :: struct {
	// Cache Line 0 (0..63 on 64-bit)
	frames:    Scan_List(Scan_Frame), // the containers on the paths, the root's first, one per builder level
	picks:     Scan_List(u32), // the demand nodes that took the coming value
	// What a key token's offsets index: the document's `src`, or the bytes a read of a text in pieces holds the keys in
	// once they lie before its window, as a delimited text's header does.
	key_text:  []u8,
	demand:    ^tape.Demand,
	has_key:   bool, // `key` holds the key of the coming value (separate byte to avoid RMW hazard with `flags`)
	flags:     Scan_Flags,
	end_of:    Scan_End, // what the next token is, when it is the `End` of a container, or `.Settled`
	facts:     bool, // `Demand.facts`
	// Whether `scanner_key_skip_hook` / `scanner_columns_hook` skips a member no step takes at its key. A scan that
	// keeps facts, which `scan_pass` places, does not, nor does a read in pieces of a format whose window may end
	// between a key and its value. A delimited window never does, so its scan sets it when it keeps no facts.
	key_skips: bool,
	dups:      tape.Duplicates, // the read's policy, resolved
	// Every step from the root is an `All` with no limit, so the members a step takes are the same in every child of
	// the root, as a walk of `.Columns` needs to pass the columns it learnt from one record in the rest.
	alike:     bool,
	// The walk gives its tokens out of text order, as a table of a TOML text that later statements add to does, so the
	// scan holds the text itself, once, one span from its first byte, and not the bytes of each token.
	scattered: bool,

	// Cache Line 1 (64..127 on 64-bit)
	key:       tape.Token, // with `has_key`, the key of the coming value
	// For each demand edge whose key met a member of an object: in the high 32 bits the generation of the object's
	// frame, in the low 32 bits the number of answers made before it. A mark is valid only for the frame of its
	// generation.
	marks:     []u64,
	answers:   Scan_List(Scan_Answer),
	// By level, the frame an element of the array at the level above opened with. The array's later elements of its
	// kind reopen with it. Valid while the array's `element` is not `End`.
	elements:  Scan_List(Scan_Frame),

	// Cache Line 2 (128..191 on 64-bit)
	live:      Scan_List(u32), // the demand nodes live in the frames, each frame's from its `live`
	record:    Scan_Record, // the first record, which a `fixed` walk's later records are made again from
	// The frames opened, so the last one's generation. Under `.Drops` `scan_drop` reuses node slots, so `scan_open`
	// and `scan_reopen_grow` call `scan_wrap_opens` if this wraps around to 0 after 2^32 frames.
	opens:     u32,
	wait_at:   tape.Node_Index, // with `facts`, the node index waiting comments mark
	pending:   int, // the paths not done

	// Cache Lines 3..8 (192..575 on 64-bit): 64-byte aligned `Builder` (384 bytes)
	b:         Builder,

	// Warm / cold fields (576+ on 64-bit)
	kept:         Scan_List(Scan_Kept),
	missing:      Scan_List(Scan_Missing),
	ring:         Scan_List(Scan_Ring), // what the scan held before each element a step from the end can still take
	tokens:       Scan_List(tape.Token), // the token of each element a replaying array's negative `Index` can still take
	// The marks of the `Name` steps of the deep demand nodes of each open frame that has them, as they were before it
	// opened, since such a step is live in the frames inside it too.
	saved:        Scan_List(u64),
	made:         []u32, // with a limited demand, the answers each path holds that no step took back
	done:         []bool, // the paths settled, a bool per path, kept while `.Settles`
	rewalk:       Rewalk, // the proc that gives this hook the value at `lo` again
	walk:         rawptr, // the walk giving this hook its tokens, which `rewalk` reads in
	replay:       hook.Replay,
	dropped:      u64, // the members the walk passed with no token since the last `End`, which the open object counts
	forced_at:    u64,
	// With `facts`, the comments before the next token start at `wait_from` in the builder's facts. They mark the node
	// `wait_at` that the token is stored at, unless the walk passes the token while that node is still the next one
	// written.
	wait_from:    int,
	passed:       tape.Node_Index, // with `facts`, the node written next when the walk last passed a value
	scratch_used: bool, // any transient scan list or marks/made/done left `room`, freed in `scanner_free`
	has_dead:     bool, // any answer in `answers` may have `dead == true`
	unordered:    bool, // `answers` may not be in ascending `pos` order
	credit:       u8, // transient escape-length credit set by a `.Credits` walk during escaped-key delivery (0 = none)
	held:         [dynamic]tape.Held_Span,
	bytes:        [dynamic]u8,
	hold_from:    u64,
	held_live:    int, // the bytes held once the last `hold_drop` ran
	// The span of the text whose bytes the keys of later nodes name, as a delimited text's header names each row's
	// cells, which a scan in pieces holds whole, once, and not per key. Empty for a text whose keys lie before their
	// values.
	head:         [2]u64,
	room:         ^Scan_Room,
	scratch:      runtime.Allocator, // allocator for transient scan lists and marks/made/done, freed in `scanner_free`
	protocol:     hook.Protocol(SCANNER_CAPS, hook.Levels(scanner_levels_held, scanner_levels_grow), hook.Unused, hook.Keeps(Builder, scanner_builder, builder_keep_whole, builder_keep_stubs)),
}

#assert(size_of(Scanner) % size_of(u64) == 0)

when size_of(rawptr) == 8 {
	#assert(offset_of(Scanner, frames) == 0)
	#assert(offset_of(Scanner, picks) == 16)
	#assert(offset_of(Scanner, key_text) == 32)
	#assert(offset_of(Scanner, demand) == 48)
	#assert(offset_of(Scanner, scattered) == 63)
	#assert(offset_of(Scanner, key) == 64)
	#assert(offset_of(Scanner, live) == 128)
	#assert(offset_of(Scanner, b) == 192)
	#assert(offset_of(Scanner, kept) == 576)
	#assert(size_of(Scanner) == 904)
}

SCANNER_CAPS :: hook.Capabilities{.Skips, .Levels, .Keeps, .Walk, .Credits, .Columns}

// Pending hook override for the next token: either the `End` of a skipped/kept container, or `.Settled` once every
// path is done without `stop_early`.
@(private)
Scan_End :: enum u8 {
	None,
	Skipped, // a container this hook skipped
	Picked,  // a container picks took, kept whole or stored as one node, its picks still in `picks`
	Settled, // every path is settled without `stop_early`, so no token is taken from here on
}

// The open stack of a scanner, which is its builder's, as `hook.Levels` reads it.
@(private = "file")
scanner_levels_held :: #force_inline proc "contextless" (h: rawptr) -> int {
	return len((^Scanner)(h).b.stack)
}

@(private = "file")
scanner_levels_grow :: #force_inline proc "contextless" (h: rawptr, want: int, _: ^hook.Regs, _: u64) -> bool {
	return builder_deepen(&(^Scanner)(h).b, want, nil, 0)
}

// The builder a scanner keeps containers with, as `hook.Keeps` reads it.
@(private = "file")
scanner_builder :: #force_inline proc "contextless" (h: rawptr) -> rawptr {
	return &(^Scanner)(h).b
}

// The index of the node `s` writes next into `h`'s builder.
scanner_cursor :: #force_inline proc "contextless" (h: ^Scanner, s: hook.Regs) -> tape.Node_Index {
	return builder_cursor(&h.b, s)
}

@(private = "file")
builder_keep_whole :: #force_inline proc "contextless" (h: rawptr, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	return builder_hook_kept((^Builder)(h), s, t)
}

@(private = "file")
builder_keep_stubs :: #force_inline proc "contextless" (h: rawptr, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	return builder_hook_stubs((^Builder)(h), s, t)
}

// Gives hook `h` the value at `lo` again from registers `s`. Returns the walk's result.
@(private)
Rewalk :: #type proc "contextless" (h: ^Scanner, s: ^hook.Regs, lo: u64) -> hook.Walk_Result

@(private)
Scan_Frame_Flag :: enum u8 {
	Whole,   // every child is kept, a path ending at the container or at one holding it
	Object,  // true for an object (`obj` arm of `u` live), false for an array (`arr` arm live)
	Passes,  // an object whose members no step takes are passed
	Alls,    // an `All` takes any member, every child is kept, or every key is
	// An array not kept whole whose positional steps are all non-negative indexes, so an element no `Index` takes is
	// passed with no picks.
	Indexed,
	// Its positional steps are all negative indexes, so each element is passed and the ones they take are read again at
	// its close.
	Replays,
	// Its positional steps are all from the end and the format cannot walk an element again, so each element they may
	// take is kept, and its nodes go once no step can take it.
	Drops,
	// An object a path ends at with grain `.Keys`, so each member no step takes is kept with its value, a container
	// value as one unread node.
	Keys,
	Deep,    // a demand node live in it is deep, so the marks of its `Name` steps are saved while it is open
	Uniform, // no live demand node is `.Bounded`: every element picks the same positional demand nodes
	// In an object that `.Passes`: its one live demand node is not deep and has multiple `Name` steps only.
	Names,
	// In an object that `.Passes` and `.Names`, every step's target is a 1-end leaf with `!(.Settles in h.flags) && h.made == nil`.
	Leaves,
	// In an object that `.Passes`: its one live demand node is not deep and has one unbounded `All` step (`u.obj.all_to`).
	All_One,
}

@(private)
Scan_Frame_Flags :: bit_set[Scan_Frame_Flag; u16]

// A container on the paths, packed into one 64-byte cache line. `.Object in flags` selects `u.obj` vs `u.arr`.
@(private)
Scan_Frame :: struct {
	count:   u64, // the children passed
	live:    u32, // its demand nodes in `Scanner.live`
	n_live:  u32,
	gen:     u32, // its generation, which the marks of its members carry
	// The number of steps its close still has to check because no child has met them: the `Name` steps of an object
	// that no member has met yet, or the `Index` steps of an array.
	unmet:   u32,
	// With `.Indexed`, or in an object that `.Passes`, the demand node of its one `Index` or `Name` step when that node
	// has no step past it, so a scalar child the step takes is kept with no picks. 0 for none.
	leaf:    u32,
	flags:   Scan_Frame_Flags,
	// For an array with no positional steps, where each element picks the same demand nodes: the kind of the element
	// whose frame `Scanner.elements` holds at the level below, else `End`. An element of that kind reopens it.
	element: tape.Kind,
	_pad:    u8,
	u:       struct #raw_union {
		obj: struct {
			lengths: u64, // a bit per length its `Name` steps have, past 63 counted from 0
			heads:   u64, // a bit per first byte its `Name` steps have, by the byte's low six bits
			tails:   u64, // a bit per last byte its `Name` steps have, by the byte's low six bits
			// In an object that `.Passes`, one more than the edge of its one live demand node's one step when that step
			// is a `Name` and the node is not deep, so a key is judged with no look at the demand node. 0 for none.
			named:   u32,
			// With `.All_One`, the target demand node of its single unbounded `All` edge.
			all_to:  u32,
		},
		arr: struct {
			fills:  u64, // the fewest elements an array has for each of its `Index` steps to take one
			places: u64, // a bit per element below 64 an `Index` step takes
			ring:   u32, // its entries in `Scanner.ring`, or in `Scanner.tokens` when it `.Replays`, `ring_k` of them
			ring_k: u32,
			_pad:   u64,
		},
	},
}

#assert(size_of(Scan_Frame) == 64)

// An answer as the walk made it, its node as `tape.answer` gives it.
@(private)
Scan_Answer :: struct {
	node:    tape.Node_Index,
	path:    u32,
	pos:     u64, // twice the value's node index, or twice the close's less one for a miss the close found
	leaf:    u32, // the demand node the answer came from
	outcome: tape.Presence,
	dead:    bool, // a repeated key or a negative index took it back
	_pad:    [2]u8,
}

#assert(size_of(Scan_Answer) == 24)

// A child kept by its place in its container, laid out as the document's kept child.
@(private)
Scan_Kept :: struct {
	node:  tape.Node_Index,
	index: u32,
}

@(private)
Scan_Missing :: struct {
	node: tape.Node_Index,
	name: string,
}

// What a scan held, as the lengths of its lists, when an element a ring keeps began. Taking the element back drops
// what the lists gained since.
@(private)
Scan_Ring :: struct {
	answers: u32,
	node:    tape.Node_Index,
	kept:    u32,
	missing: u32,
	counts:  u32,
	facts:   u32,
}

// The room a scan's lists start in, on the caller's stack, so that a scan of few paths and answers allocates no list.
// A list that outgrows its part moves to the scratch allocator, and a demand with more edges than `marks` holds, or
// more paths than `done` holds, allocates those too.
@(private)
Scan_Room :: struct {
	frames:   [8]Scan_Frame,
	elements: [8]Scan_Frame,
	live:     [16]u32,
	picks:    [32]u32,
	answers:  [16]Scan_Answer,
	kept:     [16]Scan_Kept,
	missing:  [16]Scan_Missing,
	marks:    [32]u64,
	made:     [32]u32,
	done:     [32]bool,
}

#assert(len(Scan_Room{}.picks) <= len(Scan_Room{}.marks))

// Sets up `h` as a scanner of `demand` over `src`, with `nodes`, `most` and `frames` as `builder_start` takes them.
// The node room grows as it fills. With no `rewalk` it reads each value once, keeping nodes where a replay would read a
// value again. `scratch`, when set, backs transient lists and `marks`/`made`/`done` freed in `scanner_end`.
@(private, require_results)
scanner_start :: proc(h: ^Scanner, src: []u8, format: ^tape.Format, demand: ^tape.Demand, dups: tape.Duplicates, read: tape.Read_Options, rewalk: Rewalk, nodes, most: int, frames: []u64, room: ^Scan_Room, allocator: runtime.Allocator, lent: []tape.Node = nil, budget: ^hook.Memory_Budget = nil, scratch: runtime.Allocator = {}) -> (err: runtime.Allocator_Error) {
	scratch_alloc := scratch if scratch.procedure != nil else allocator
	builder_start(&h.b, src, format, nodes, most, frames, allocator, budget, lent, scratch = scratch_alloc)
	if h.b.err != nil {
		h.demand = nil
		return h.b.err
	}
	h.demand = demand
	h.rewalk = rewalk
	h.dups = tape.read_dups(format, dups)
	h.facts = demand.facts
	h.key_skips = !demand.facts
	alike := len(demand.nodes) > 0 && demand.nodes[0].n_edges > 0
	if alike {
		root := &demand.nodes[0]
		for e in demand.edges[root.edges:][:root.n_edges] {
			if all, ok := e.step.(tape.All); !ok || all.limit > 0 {
				alike = false
				break
			}
		}
	}
	h.alike = alike
	flags: Scan_Flags
	if .Rewalk in format.caps && rewalk != nil {
		flags += {.Rewalks}
	}
	if read.stop_early {
		flags += {.Stop}
	}
	if read.stop_early || !demand.facts && (demand.limited || demand.cuts) {
		flags += {.Settles}
	}
	h.flags = flags
	h.key = {}
	h.forced_at = 0
	h.held, h.bytes = nil, nil
	h.room = room
	h.scratch = scratch_alloc
	h.marks, h.made, h.done = nil, nil, nil
	h.frames, h.elements, h.live, h.picks, h.answers, h.kept, h.missing, h.ring, h.tokens, h.saved = {}, {}, {}, {}, {}, {}, {}, {}, {}, {}
	scan_reset_state(h, src, demand, allocator)
	defer if err != nil {
		scanner_free(h)
		_, _ = builder_end(&h.b, {}, 0, err)
		h.demand = nil
	}
	made := len(demand.paths) if demand.limited else 0
	if len(demand.edges) <= len(room.marks) && len(demand.paths) <= len(room.done) {
		h.marks, h.done = room.marks[:len(demand.edges)], room.done[:len(demand.paths)]
		if made > 0 {
			h.made = room.made[:made]
		}
	} else {
		// The marks, the answers made and the settled paths share one block from `h.scratch`.
		marks_u := u64(len(demand.edges)) * size_of(u64)
		counts_u := u64(made) * size_of(u32)
		total_u := marks_u + counts_u + u64(len(demand.paths))
		if total_u > u64(max(int)) {
			return .Out_Of_Memory
		}
		marks, counts, total := int(marks_u), int(counts_u), int(total_u)
		if total > 0 && h.scratch.procedure == nil {
			return .Out_Of_Memory
		}
		block, merr := runtime.mem_alloc_non_zeroed(total, align_of(u64), h.scratch)
		if e := hook.took(merr, raw_data(block), total); e != nil {
			return e
		}
		h.scratch_used = true
		h.marks = ([^]u64)(raw_data(block))[:len(demand.edges)]
		if made > 0 {
			h.made = ([^]u32)(raw_data(block[marks:]))[:made]
		}
		h.done = ([^]bool)(raw_data(block[marks + counts:]))[:len(demand.paths)]
	}
	scan_lists_reset(h, room)
	// Every pick of a value or key is of a distinct edge, or the root, so `picks` never grows past this.
	if !scan_reserve(h, &h.picks, len(demand.edges) + 1) {
		err = h.b.err
	}
	return
}

// Starts `h` for another value of the read it was started for by `scanner_start` and ended by `scanner_end`, with the
// same arguments. What the demand and the read fix is kept, all per-record state is reset, and the lists go back to
// `room`. A scanner never started, with a different demand/room/scratch, or whose marks or picks outgrow the room, is
// started as `scanner_start` does.
@(private, require_results)
scanner_restart :: proc(h: ^Scanner, src: []u8, format: ^tape.Format, demand: ^tape.Demand, dups: tape.Duplicates, read: tape.Read_Options, rewalk: Rewalk, nodes, most: int, frames: []u64, room: ^Scan_Room, allocator: runtime.Allocator, lent: []tape.Node = nil, budget: ^hook.Memory_Budget = nil, scratch: runtime.Allocator = {}) -> runtime.Allocator_Error {
	scratch_alloc := scratch if scratch.procedure != nil else allocator
	if h.demand != demand || h.room != room || h.scratch != scratch_alloc || len(demand.edges) >= len(room.picks) || len(demand.paths) > len(room.done) {
		return scanner_start(h, src, format, demand, dups, read, rewalk, nodes, most, frames, room, allocator, lent, budget, scratch)
	}
	if h.b.doc.allocator == allocator {
		builder_again(&h.b, src, format, nodes, most, frames, budget, lent)
	} else {
		builder_start(&h.b, src, format, nodes, most, frames, allocator, budget, lent, scratch = scratch_alloc)
	}
	if h.b.err != nil {
		return h.b.err
	}
	h.flags &= {.Rewalks, .Stop, .Settles}
	scan_reset_state(h, src, demand, allocator)
	scan_lists_reset(h, room)
	return nil
}

@(private = "file")
scan_reset_state :: #force_inline proc "contextless" (h: ^Scanner, src: []u8, demand: ^tape.Demand, allocator: runtime.Allocator) {
	if h.facts {
		h.b.flags += {.Keep_Facts}
	}
	h.key_text = src
	h.scattered, h.has_key, h.scratch_used = false, false, false
	h.has_dead, h.unordered, h.credit = false, false, 0
	h.walk, h.dropped = nil, 0
	h.end_of, h.opens, h.pending, h.passed, h.wait_at = .None, 0, len(demand.paths), tape.NO_NODE, tape.NO_NODE
	h.wait_from, h.hold_from, h.held_live, h.head = 0, 0, 0, {}
	h.held.allocator, h.bytes.allocator = allocator, allocator
	h.replay, h.record = {}, {}
}

// Points the scan's lists at `room`, empty, and clears its marks, answers made and settled paths. No frame has
// generation 0, so a zero mark is valid for none.
@(private = "file")
scan_lists_reset :: proc "contextless" (h: ^Scanner, room: ^Scan_Room) {
	scan_list_room(&h.frames, room.frames[:])
	scan_list_room(&h.elements, room.elements[:])
	scan_list_room(&h.live, room.live[:])
	scan_list_room(&h.picks, room.picks[:])
	scan_list_room(&h.answers, room.answers[:])
	scan_list_room(&h.kept, room.kept[:])
	scan_list_room(&h.missing, room.missing[:])
	h.ring, h.tokens, h.saved = {}, {}, {}
	if len(h.marks) > 0 {
		intrinsics.mem_zero(raw_data(h.marks), len(h.marks) * size_of(u64))
	}
	if len(h.made) > 0 {
		intrinsics.mem_zero(raw_data(h.made), len(h.made) * size_of(u32))
	}
	if len(h.done) > 0 {
		intrinsics.mem_zero(raw_data(h.done), len(h.done))
	}
}

@(private = "file")
scan_list_room :: #force_inline proc "contextless" (list: ^Scan_List($T), room: []T) {
	list^ = {data = raw_data(room), len = 0, cap = u32(len(room))}
}

@(private, require_results)
list_slice :: #force_inline proc "contextless" (list: Scan_List($T)) -> []T {
	return list.data[:list.len]
}

// Whether `p` is in `room` (`room_size` bytes). Unsigned subtraction wraps safely because the room is a single
// contiguous object that cannot straddle address 0.
@(private, require_results)
ptr_in_room :: #force_inline proc "contextless" (room, p: rawptr, room_size: uintptr) -> bool {
	return uintptr(p) - uintptr(room) < room_size
}

@(private)
free_room_list :: #force_inline proc(data: rawptr, cap_bytes: int, room: rawptr, room_size: uintptr, allocator: runtime.Allocator) {
	if data != nil && !ptr_in_room(room, data, room_size) {
		runtime.mem_free_with_size(data, cap_bytes, allocator)
	}
}

// Returns the partial document the walk built, or the error that ended it with everything freed. `regs` are the hook's
// registers at the walk's end and `root_close` is the end of the root value.
@(private, require_results)
scanner_end :: proc(h: ^Scanner, regs: hook.Regs, root_close: u64, err: tape.Error) -> (doc: tape.Document, e: tape.Error) {
	defer if intrinsics.expect(h.scratch_used || .Holds in h.flags, false) {
		scanner_free(h)
	}
	regs := regs
	e = err
	if e == nil {
		e = builder_error(&h.b)
	}
	if e == nil && (.Stopped in h.flags || h.end_of == .Settled) {
		// The containers the stop left open are on the paths, their counts not known, as their ends were not read. A
		// replaying array stops only in its replay, with every element passed, so its count is known.
		for regs.c > 0 {
			f := h.frames.data[regs.c - 1]
			open := tape.Node_Index(regs.b >> 32)
			if .Replays not_in f.flags {
				f.count = 0
			}
			regs = scan_close_partial(h, regs, f.count)
			if .Replays not_in f.flags {
				h.b.doc.nodes[open].spelling |= tape.MAX_CHILDREN
			}
		}
	}
	if e == nil && len(h.b.doc.facts) > 0 {
		scan_check_facts(h, regs)
	}
	stopped := .Stopped in h.flags
	doc, e = builder_end(&h.b, regs, 0 if stopped else root_close, e)
	if e != nil {
		return
	}
	if stopped {
		doc.flags += {.Stopped}
	}
	if refused := scan_lists(h, &doc, list_slice(h.answers), list_slice(h.missing), h.made); refused != nil {
		tape.destroy(&doc)
		return {}, refused
	}
	if .Holds in h.flags {
		if refused := hold_spans(h, &doc); refused != nil {
			tape.destroy(&doc)
			return {}, refused
		}
		doc.src = h.bytes[:]
		doc.flags += {.Owns_Src}
		h.bytes = {}
	}
	return
}

// Makes room in `list` for `n` more entries. False once a growth is refused, which sets the builder's error.
@(private, require_results)
scan_reserve :: #force_inline proc "contextless" (h: ^Scanner, list: ^Scan_List($T), n: int) -> bool {
	if int(list.cap) - int(list.len) >= n {
		return true
	}
	return scan_grow_to(h, (^Scan_Raw_List)(list), size_of(T), align_of(T), int(list.len) + n)
}

// Appends `v` to a list `scan_reserve` made room in.
// `#no_bounds_check` invariant: caller proved `list.len < list.cap` (e.g. `picks` reserved for `len(edges) + 1`).
@(private)
scan_put :: #force_inline proc "contextless" (list: ^Scan_List($T), v: T) #no_bounds_check {
	list.data[list.len] = v
	list.len += 1
}

// Appends `v` to a list of the scan. A refused growth is held in the builder's error, which ends the walk.
@(private)
scan_push :: #force_inline proc "contextless" (h: ^Scanner, list: ^Scan_List($T), v: T) #no_bounds_check {
	if list.len == list.cap && !scan_grow_to(h, (^Scan_Raw_List)(list), size_of(T), align_of(T), int(list.len) + 1) {
		return
	}
	list.data[list.len] = v
	list.len += 1
}

@(private, cold, require_results)
room_grow_raw :: #force_no_inline proc "contextless" (
	ctx: runtime.Context,
	allocator: runtime.Allocator,
	budget: ^hook.Memory_Budget,
	cur_data: rawptr,
	cur_len, cur_cap, size, align, least: int,
	in_room: bool,
	min_room_cap: int,
	quad_burst: bool,
) -> (data: rawptr, got: int, err: runtime.Allocator_Error) {
	max_items := max(int) / size
	when size_of(int) > 4 {
		max_items = min(max_items, int(max(u32)))
	}
	if least > max_items || allocator.procedure == nil {
		return nil, 0, .Out_Of_Memory
	}
	context = ctx
	doubled := 2 * cur_cap if cur_cap <= max_items / 2 else max_items
	want := min(max(doubled, 8, least), max_items)
	if min_room_cap > 0 {
		want = min(max(want, min_room_cap), max_items)
	} else if quad_burst && cur_cap < 65_536 && cur_cap <= max_items / 4 {
		want = min(max(4 * cur_cap, want), max_items)
	}
	want = budget_grow_cap(budget, want, least, 0 if in_room else cur_cap, max_items, size)
	raw: []u8
	raw, got, err = tape.alloc_backoff(nil if in_room else cur_data, cur_cap, want, least, size, align, allocator)
	if err != nil {
		return raw_data(raw), got, err
	}
	if in_room && cur_len > 0 {
		runtime.mem_copy_non_overlapping(raw_data(raw), cur_data, cur_len * size)
	}
	return raw_data(raw), got, nil
}

@(private = "file", cold, require_results)
scan_grow_to :: #force_no_inline proc "contextless" (h: ^Scanner, list: ^Scan_Raw_List, size, align, least: int) -> bool {
	in_room := ptr_in_room(h.room, list.data, size_of(Scan_Room))
	min_room_cap := 256 if in_room && h.b.budget == nil && size <= 32 else 0
	quad_burst := h.b.budget == nil && size == size_of(Scan_Answer) && len(h.b.doc.src) >= 1 << 18
	data, got, err := room_grow_raw(h.b.ctx, h.scratch, h.b.budget, list.data, int(list.len), int(list.cap), size, align, least, in_room, min_room_cap, quad_burst)
	if err != nil {
		if !in_room && got > 0 {
			list.data, list.cap = data, u32(got)
		}
		if h.b.err == nil {
			h.b.err = err
		}
		return false
	}
	list.data, list.cap = data, u32(got)
	h.scratch_used = true
	return true
}

@(private = "file")
scanner_free :: proc(h: ^Scanner) {
	free_list :: #force_inline proc(h: ^Scanner, list: ^Scan_List($T)) {
		free_room_list(list.data, int(list.cap) * size_of(T), h.room, size_of(Scan_Room), h.scratch)
		list^ = {}
	}
	free_list(h, &h.frames)
	free_list(h, &h.elements)
	free_list(h, &h.live)
	free_list(h, &h.picks)
	free_list(h, &h.answers)
	free_list(h, &h.kept)
	free_list(h, &h.missing)
	free_list(h, &h.ring)
	free_list(h, &h.tokens)
	free_list(h, &h.saved)
	if h.held != nil {
		delete(h.held)
	}
	if h.bytes != nil {
		delete(h.bytes)
	}
	h.held, h.bytes = nil, nil
	if raw_data(h.marks) != nil && !ptr_in_room(h.room, raw_data(h.marks), size_of(Scan_Room)) {
		runtime.mem_free_with_size(raw_data(h.marks), len(h.marks) * size_of(u64) + len(h.made) * size_of(u32) + len(h.done), h.scratch)
		h.marks, h.made, h.done = nil, nil, nil
	}
	h.scratch_used = false
}
