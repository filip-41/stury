// Factored held-container data structures, constants, and build-time descriptors.
package check

import "base:runtime"
import "stury:lib/base/regex"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private)
MAX_FACTOR_PARTS :: 64

@(private)
MAX_FACTOR_PATTERNS :: 8

@(private)
CLOSING_ROOT :: u8(255)

@(private)
MAX_FACTOR_DEPTH :: 64

// Nesting limit of the gather, which also bounds the native recursion of `eval_parts`, `op_can_pass`,
// `emit_op_errors` and `gather_container`.
@(private)
MAX_GATHER_DEPTH :: 32

// Elements or members of a container `const` or `enum` value that factoring accepts. Each costs a compiled member
// of its own, so larger values stay on the unfactored path.
@(private)
MAX_FACTOR_CONST_LEN :: 1024

// Enum candidates of a container `enum` that are merged into one table.
@(private)
MAX_ENUM_CANDIDATES :: 16

@(private)
INLINE_FACTORED :: 4

@(private)
Factor_Op_Kind :: enum u8 {
	Part,
	All,
	Any,
	One,
	Not,
	If,
	Any_Mask,
	One_Mask,
}

@(private)
Factor_Op :: struct {
	kind:    Factor_Op_Kind,
	bit:     u8,
	is_enum: bool,
	first:   i16,
	count:   i16,
	else_op: i16,
	mask:    u64,
	site:    []tape.Step,
}

@(private)
Member_Site :: struct {
	parts: u64,
	site:  []tape.Step,
}

@(private)
Factor_Table :: struct {
	keys:  []string,
	parts: []u64,
	all:   u64,
}

@(private)
Factor_Leaf :: struct {
	leaf:  i32,
	parts: u64,
	sites: []Member_Site,
}

@(private)
Factor_Choice :: struct {
	record: i32,
	parts:  u64,
	sites:  []Member_Site,
}

@(private)
Factor_Member :: struct {
	evals:        u64,
	refuse:       u64,
	table:        ^Factor_Table,
	table_leaves: []Factor_Leaf,
	leaves:       []Factor_Leaf,
	choices:      []Factor_Choice,
	refuse_sites: []Member_Site,
}

@(private)
Part_Const_Kind :: enum u8 {
	None,
	Const,
	Enum,
}

@(private)
Part_Meta :: struct {
	site:       []tape.Step,
	fail_leaf:  i32,
	const_kind: Part_Const_Kind,
	uneval_kw:  string,
}

@(private)
Factored_Err_Kind :: enum u8 {
	Direct,
	Choice_Span,
}

@(private)
Factored_Err :: struct {
	no_emit_mask: u64,
	at:           u64,
	elem_idx:     u64,
	keyword:      string,
	expected:     string,
	member_name:  string,
	extra_kw:     string,
	sites:        []Member_Site,
	choice_from:  i32,
	choice_to:    i32,
	base_kw_len:  i32,
	kind:         Factored_Err_Kind,
	err_kind:     Error_Kind,
	member_owned: bool,
	has_member:   bool,
	part:         u8,
}

@(private)
Seen_Member_Pos :: struct {
	name:       string,
	val_at:     u64,
	member_idx: i32,
	cls:        u8,
	name_owned: bool,
}

@(private)
Factor_Required :: struct {
	member: i32,
	parts:  u64,
}

@(private)
Factor_Presence :: struct {
	member: i32,
	part:   u8,
}

// Per-part count constraint (`minProperties`/`maxProperties` or `minItems`/`maxItems`).
@(private)
Factor_Count :: struct {
	min_n: u64,
	max_n: u64,
	parts: u64,
}

@(private)
Factor_Closing :: struct {
	part:        u8,
	is_false:    bool,
	can_emit:    bool,
	root_op:     i16,
	leaf:        i32,
	record:      i32,
	always_eval: u64,
	site:        []tape.Step,
}

@(private)
Factor_Contains :: struct {
	min_contains: u64,
	max_contains: u64,
	record:       i32,
	evals:        bool,
	part:         u8,
}

@(private)
Uneval_Fail :: struct {
	evals:        u64,
	elem_idx:     u64,
	at:           u64,
	fails:        rules.Failures,
	member_name:  string,
	leaf:         i32,
	choice_from:  i32,
	choice_to:    i32,
	base_kw_len:  i32,
	closing_idx:  u16,
	is_choice:    bool,
	member_owned: bool,
}

@(private)
Factor_Dep_Required :: struct {
	trigger:   i32,
	wants:     []i32,
	parts:     u64,
	keyword:   string,
	want_mask: u64, // member bits of `wants`, set only when the factor has at most 64 members
}

@(private)
Factor_Keys :: struct {
	leaf:   i32,
	record: i32,
	parts:  u64,
	sites:  []Member_Site,
}

// `ops[0]` is a copy of the root op, so every other op sits one place above its build index.
// `block` is the first of `members` meta entries, and the end record sits at `block + members`.
// `monotone` means the ops hold no `Not` or `If`, so a failed part never turns a failed circuit into a pass.
// `direct_errors` means the ops are only parts and `All`, and no closings exist, so each failed part names its own error.
// `no_emit_mask` holds the parts whose errors the circuit does not collect, every part below a choice among them, so a
// check without `arm_errors` names from the circuit each failed part outside a choice and each failed choice once.
@(private)
Factor :: struct {
	block:               i32,
	members:             i32,
	spine_leaf:          i32,
	attrs:               i32,   // 1 + record index of compiled XML attribute object block, 0 for none
	cm:                  i32,   // 1 + content model index into `Plan.content_models`, 0 for none
	monotone:            bool,
	direct_errors:       bool,
	uneval_false:        bool,
	has_false_closings:  bool,
	has_schema_closings: bool,
	need_key_name:       bool,
	has_replay_op:       bool,
	ops:                 []Factor_Op,
	patterns:            []^regex.Regex,
	class0:              ^Factor_Member,
	classes:             []^Factor_Member,
	required:            []Factor_Required,
	dep_required:        []Factor_Dep_Required,
	keys:                []Factor_Keys,
	presence:            []Factor_Presence,
	counts:              []Factor_Count,
	closings:            []Factor_Closing,
	part_meta:           []Part_Meta,
	all_parts:           u64,
	eval_all:            u64,
	no_emit_mask:        u64,
	replay_parts:        u64,
	required_mask:       u64,   // union of required member bits, set only when `members <= 64`
	presence_mask:       u64,   // union of presence member bits, set only when `members <= 64`
	req_parts:           []u64, // per-member required part masks indexed by member, nil unless `members <= 64`
	pres_parts:          []u64, // per-member presence part masks indexed by member, nil unless `members <= 64`
	arr:                 ^Factor_Array,
}

@(private)
Factored_Extra :: struct {
	unknown_hi:      [3]u64,
	uneval_err_seen: u64,
	has_unk_hi:      bool,
	uneval_fails:    [dynamic]Uneval_Fail,
}

@(private)
Factored_Close_Flag :: enum u8 {
	Passed,
	Arr_Unique_Failed,
	Emitted,
	Uneval_Only_Fail,
}

@(private)
Factored_Close_Flags :: bit_set[Factored_Close_Flag; u8]

@(private)
Factored_Open :: struct {
	factor:              ^Factor,
	owner:               ^Record,
	failed:              u64,
	seen_mask:           u64,
	seen_wide:           []u64,
	seen_count:          u64,
	unknown_classes:     u64,
	active_member:       ^Factor_Member,
	saved_sink:          ^Sink,
	open_at:             u64,
	arr_state:           ^Arr_Open_State,
	doc:                 ^tape.Document,
	extra:               ^Factored_Extra,
	err_entries:         [dynamic]Factored_Err,
	seen_pos:            [dynamic]Seen_Member_Pos,
	choice_sink:         ^Sink,
	choice_no_member:    [dynamic]bool,
	doc_node:            tape.Node_Index,
	active_choice:       i32,
	parent_sp:           i32,
	unk_tracker:         i32,
	choice_mark:         i32,
	choice_base_kw:      i32,
	outer_kw_len:        i32,
	outer_kw_sp:         i32,
	cur_seen_idx:        i32,
	active_closing:      i16,
	cur_seen_cls:        u8,
	last_cls:            u8,
	saved_choice_fo:     i8,
	saved_quiet:         bool,
	saved_buffering:     bool,
	saved_no_factor:     bool,
	saved_failed:        bool,
	using_inline_uniq:   bool,
	arr_unique_failed:   bool,
	choice_sink_entered: bool,
	collect_errors:      bool,
	_pad:                [7]u8,
}

@(private)
Factor_Build :: struct {
	b:            ^Builder,
	d:            ^rules.Description,
	arena:        runtime.Allocator,
	tables:       runtime.Allocator,
	parts:        [dynamic]Part_Info,
	ops:          [dynamic]Factor_Op,
	patterns:     [dynamic]string,
	pat_re:       [dynamic]^regex.Regex,
	closings:     [dynamic]Factor_Closing,
	presence:     [dynamic]Presence_Build,
	contains:     [dynamic]Factor_Contains,
	root_attrs:   i32,
	root_cm:      i32,
	spine_unique: bool,
	ok:           bool,
}

@(private)
Part_Info :: struct {
	min_members:   u64,
	max_members:   u64,
	site:          []tape.Step,
	uneval_kw:     string,
	const_vals:    []rules.Member_Value,
	const_arr:     []rules.Value,
	presence_name: string,
	obj:           i32,
	arr:           i32,
	scope:         i32,
	fail_leaf:     i32,
	add_node:      rules.Node_Index,
	keys_node:     rules.Node_Index,
	keys_scope:    i32,
	const_kind:    Part_Const_Kind,
	eval_all:      bool,
	add_false:     bool,
	add_uneval:    bool,
	keys_holds:    bool,
	no_eval:       bool,
	is_const:      bool,
	unique_items:  bool,
	is_contains:   bool,
	is_presence:   bool,
}

@(private)
Presence_Build :: struct {
	name: string,
	part: u8,
}

@(private)
Choice_Sink_Guard :: struct {
	sink:      ^Sink,
	quiet:     bool,
	buffering: bool,
	choice_fo: i8,
}
