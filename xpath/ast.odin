package xpath

import "base:runtime"

// W3C XPath 1.0 AST, compiled immutable `Program`, namespace bindings, and compile error types.

DEFAULT_MAX_DEPTH :: 256
MAX_COMPILE_DEPTH :: 512
DEFAULT_MAX_STEPS :: u64(10_000_000)

Expr_Id :: distinct i32
NO_EXPR :: Expr_Id(-1)

Compile_Error_Kind :: enum u8 {
	None,
	Syntax,
	Semantic,
	Depth,
	Memory,
}

Compile_Error :: struct {
	kind:    Compile_Error_Kind,
	offset:  int,
	message: string,
}

Ns_Binding :: struct {
	prefix: string,
	uri:    string,
}

Compile_Options :: struct {
	max_depth:  int,          // 0 => DEFAULT_MAX_DEPTH (clamped to MAX_COMPILE_DEPTH)
	namespaces: []Ns_Binding, // static prefix -> URI bindings baked into the compiled Program
}

Axis :: enum u8 {
	Child,
	Descendant,
	Descendant_Or_Self,
	Parent,
	Ancestor,
	Ancestor_Or_Self,
	Following_Sibling,
	Preceding_Sibling,
	Following,
	Preceding,
	Attribute,
	Namespace,
	Self,
}

Node_Test_Kind :: enum u8 {
	Any,         // `*`
	Name,        // `local` or `prefix:local`
	Prefix_Wild, // `prefix:*`
	Node,        // `node()`
	Text,        // `text()`
	Comment,     // `comment()`
	Pi,          // `processing-instruction()` (matches any PI)
	Pi_Target,   // `processing-instruction('target')` (empty target matches none)
}

Step :: struct {
	prefix:    string, // non-empty for `prefix:local` or `prefix:*`
	name:      string, // local name for `.Name`, or PI target for `.Pi_Target`
	pred_lo:   u32,
	pred_n:    u32,
	axis:      Axis,
	test_kind: Node_Test_Kind,
}

Func_Id :: enum u8 {
	Last,
	Position,
	Count,
	Id,
	Local_Name,
	Namespace_Uri,
	Name,
	String,
	Concat,
	Starts_With,
	Contains,
	Substring_Before,
	Substring_After,
	Substring,
	String_Length,
	Normalize_Space,
	Translate,
	Boolean,
	Not,
	True,
	False,
	Lang,
	Number,
	Sum,
	Floor,
	Ceiling,
	Round,
}

Expr_Kind :: enum u8 {
	Path,           // location path (`path.absolute`, `path.step_lo..+step_n`)
	Filter,         // primary `filter.left` + `filter.pred_lo..+pred_n` + optional trailing `filter.step_lo..+step_n`
	Union,          // `bin.left | bin.right`
	Or,             // `bin.left or bin.right`
	And,            // `bin.left and bin.right`
	Eq,             // `bin.left = bin.right`
	Neq,            // `bin.left != bin.right`
	Lt,             // `bin.left < bin.right`
	Le,             // `bin.left <= bin.right`
	Gt,             // `bin.left > bin.right`
	Ge,             // `bin.left >= bin.right`
	Add,            // `bin.left + bin.right`
	Sub,            // `bin.left - bin.right`
	Mul,            // `bin.left * bin.right`
	Div,            // `bin.left div bin.right`
	Mod,            // `bin.left mod bin.right`
	Neg,            // `-bin.left`
	Literal_String, // `lit.str`
	Literal_Number, // `num`
	Func_Call,      // `call.func`, `call.arg_lo..+arg_n`
	Var_Ref,        // `$lit.prefix:lit.str` or `$lit.str`
}

Expr_Payload :: struct #raw_union {
	path: struct {
		step_lo:  u32,
		step_n:   u32,
		absolute: bool,
	},
	filter: struct {
		left:    Expr_Id,
		pred_lo: u32,
		pred_n:  u32,
		step_lo: u32,
		step_n:  u32,
	},
	bin: struct {
		left:  Expr_Id,
		right: Expr_Id,
	},
	call: struct {
		arg_lo: u32,
		arg_n:  u32,
		func:   Func_Id,
	},
	num: f64,
	lit: struct {
		str:    string,
		prefix: string,
	},
}

Expr :: struct {
	using payload: Expr_Payload,
	kind:          Expr_Kind,
}

// Immutable, thread-safe compiled XPath 1.0 program.
Program :: struct {
	src:                 string, // owned clone of source expression (all AST strings slice this)
	exprs:               []Expr,
	steps:               []Step,
	preds:               []Expr_Id,
	args:                []Expr_Id,
	namespaces:          []Ns_Binding,
	root:                Expr_Id,
	uses_namespace_axis: bool,
	allocator:           runtime.Allocator,
}

destroy_program :: proc(p: ^Program) {
	if p == nil {
		return
	}
	alloc := p.allocator
	for ns in p.namespaces {
		delete(ns.prefix, alloc)
		delete(ns.uri, alloc)
	}
	delete(p.namespaces, alloc)
	delete(p.args, alloc)
	delete(p.preds, alloc)
	delete(p.steps, alloc)
	delete(p.exprs, alloc)
	delete(p.src, alloc)
	free(p, alloc)
}
