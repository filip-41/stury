package render

import "base:intrinsics"
import "base:runtime"
import "core:io"
import "stury:lib/base/kernel"
import base_sort "stury:lib/base/sort"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Plain-text aligned table and GitHub-Flavored Markdown pipe-table renderers over `tape.Document`.

Mode :: enum u8 {
	Table,
	Markdown,
}

Options :: struct {
	node:      tape.Node_Index,
	sort_keys: bool,
	compact:   bool,
	no_header: bool, // plain-text tables only; ignored by Markdown
	max_width: int,  // 0 = unbounded; >0 shrinks widest columns and truncates overflow cells with `…`
	color:     bool, // ANSI styling on plain-text tables only; ignored by Markdown
}

// Writes `doc` as an aligned plain-text table or GitHub-Flavored Markdown pipe table into a buffer owned by the caller.
@(require_results)
write :: proc(doc: ^tape.Document, mode := Mode.Table, opts := Options{}, allocator := context.allocator) -> (text: []u8, err: write.Error) {
	return render_doc({}, doc, mode, opts, allocator)
}

// Streams `doc` as an aligned plain-text table or GitHub-Flavored Markdown pipe table into `sink`.
@(require_results)
write_to :: proc(sink: io.Writer, doc: ^tape.Document, mode := Mode.Table, opts := Options{}, allocator := context.allocator) -> write.Error {
	if sink.procedure == nil {
		return tape.Bad_Option{"sink"}
	}
	_, err := render_doc(sink, doc, mode, opts, allocator)
	return err
}

// Streams a 0-row header for explicit column names as a plain-text table or GitHub-Flavored Markdown pipe table into `sink`.
// Honors `sort_keys`, `compact`, `color`, `max_width`, `no_header` (plain-text tables only), and cell escaping.
@(require_results)
write_empty_header :: proc(sink: io.Writer, headers: []string, mode := Mode.Table, opts := Options{}, allocator := context.allocator) -> write.Error {
	if sink.procedure == nil {
		return tape.Bad_Option{"sink"}
	}
	if allocator.procedure == nil {
		return .Out_Of_Memory
	}
	if len(headers) == 0 || (mode == .Table && opts.no_header) {
		return nil
	}
	grid: Render_Grid
	grid.text_buf.allocator, grid.headers.allocator, grid.cells.allocator = allocator, allocator, allocator
	defer grid_destroy(&grid)
	if opts.sort_keys && len(headers) > 1 {
		key_buf := make([dynamic]u8, 0, 64, allocator)
		defer delete(key_buf)
		spans := make([]Key_Span, len(headers), allocator) or_return
		defer delete(spans, allocator)
		for h, i in headers {
			lo := len(key_buf)
			append(&key_buf, h) or_return
			spans[i] = {lo = lo, n = len(h)}
		}
		sort_spans(spans, key_buf[:])
		for sp in spans {
			lo := len(grid.text_buf)
			w := append_escaped(&grid.text_buf, key_buf[sp.lo:][:sp.n], mode) or_return
			append(&grid.headers, Cell_Span{lo = lo, n = len(grid.text_buf) - lo, width = w, kind = .Text}) or_return
		}
	} else {
		for h in headers {
			lo := len(grid.text_buf)
			w := append_escaped(&grid.text_buf, transmute([]u8)h, mode) or_return
			append(&grid.headers, Cell_Span{lo = lo, n = len(grid.text_buf) - lo, width = w, kind = .Text}) or_return
		}
	}
	_, err := render_grid_emit(&grid, mode, opts, sink, allocator)
	return err
}

// Writes a batch of record documents as one unified aligned plain-text or Markdown table into a buffer owned by the caller.
@(require_results)
write_docs :: proc(docs: []tape.Document, mode := Mode.Table, opts := Options{}, allocator := context.allocator) -> (text: []u8, err: write.Error) {
	if allocator.procedure == nil {
		return nil, .Out_Of_Memory
	}
	grid: Render_Grid
	defer grid_destroy(&grid)
	grid_build_docs(&grid, docs, mode, opts, allocator) or_return
	return render_grid_emit(&grid, mode, opts, {}, allocator)
}

@(private)
Cell_Kind :: enum u8 {
	Empty   = 0, // absent or null; ignored by auto numeric-column detection
	Numeric = 1,
	Text    = 2,
}

@(private)
Cell_Span :: struct {
	lo, n, width: int,
	kind:         Cell_Kind,
}

@(private)
Render_Grid :: struct {
	text_buf: [dynamic]u8,
	headers:  [dynamic]Cell_Span,
	cells:    [dynamic]Cell_Span,
	rows:     int,
}

@(private = "file")
COLUMN_GAP_STR :: "  "
@(private = "file")
FILL_SPACES :: u64(0x2020_2020_2020_2020)
@(private = "file")
FILL_DASHES :: u64(0x2D2D_2D2D_2D2D_2D2D)

// Inline column capacity before `Column_Metrics` spills to the caller's allocator.
@(private = "file")
METRIC_STACK_COLS :: 64

// Column widths and auto right-alignment flags, stack-backed up to `METRIC_STACK_COLS`.
// Must not be copied after `column_metrics_compute`, as slices alias inline buffers when `len <= METRIC_STACK_COLS`.
@(private = "file")
Column_Metrics :: struct {
	widths:     []int,
	right:      []bool,
	widths_buf: [METRIC_STACK_COLS]int,
	right_buf:  [METRIC_STACK_COLS]bool,
	allocator:  runtime.Allocator,
}

@(private = "file", require_results)
render_doc :: proc(sink: io.Writer, doc: ^tape.Document, mode: Mode, opts: Options, allocator: runtime.Allocator) -> (text: []u8, err: write.Error) {
	if doc == nil {
		return nil, tape.Bad_Option{"doc"}
	}
	if allocator.procedure == nil {
		return nil, .Out_Of_Memory
	}
	grid: Render_Grid
	defer grid_destroy(&grid)
	grid_build_doc(&grid, doc, mode, opts, allocator) or_return
	return render_grid_emit(&grid, mode, opts, sink, allocator)
}

@(private = "file", require_results)
render_grid_emit :: proc(grid: ^Render_Grid, mode: Mode, opts: Options, sink: io.Writer, allocator: runtime.Allocator) -> (text: []u8, err: write.Error) {
	if len(grid.headers) == 0 || (mode == .Table && opts.no_header && grid.rows == 0) {
		return nil, nil
	}
	out: write.Out
	doubled := len(grid.text_buf) * 2 if len(grid.text_buf) <= max(int) / 2 else len(grid.text_buf)
	hint := 0 if sink.procedure != nil else max(doubled, write.ROOM_MAX)
	if e := write.out_start(&out, allocator, sink, hint); e != nil {
		return nil, e
	}
	err = emit_plain_table(&out, grid, opts, allocator) if mode == .Table else emit_markdown_table(&out, grid, opts, allocator)
	if err != nil {
		write.out_drop(&out)
		return nil, err
	}
	return write.out_finish(&out)
}

@(private = "file")
grid_destroy :: proc(g: ^Render_Grid) {
	delete(g.text_buf)
	delete(g.headers)
	delete(g.cells)
	g^ = {}
}

@(private = "file")
column_metrics_drop :: proc(m: ^Column_Metrics) {
	if len(m.widths) > METRIC_STACK_COLS {
		runtime.mem_free_with_size(raw_data(m.widths), len(m.widths) * size_of(int), m.allocator)
	}
	if len(m.right) > METRIC_STACK_COLS {
		runtime.mem_free_with_size(raw_data(m.right), len(m.right), m.allocator)
	}
	m^ = {}
}

// Computes column widths (when `want_widths`) and per-column auto numeric right-alignment in one row-major pass.
// Invariant: `len(grid.cells) >= grid.rows * len(grid.headers)`.
@(private = "file", require_results)
column_metrics_compute :: proc(
	m: ^Column_Metrics,
	grid: ^Render_Grid,
	no_header, want_widths: bool,
	min_left, min_right: int,
	allocator: runtime.Allocator,
) -> runtime.Allocator_Error #no_bounds_check {
	m.widths, m.right, m.allocator = nil, nil, allocator
	cols := len(grid.headers)

	if want_widths {
		if cols <= METRIC_STACK_COLS {
			m.widths = m.widths_buf[:cols]
		} else {
			if cols > max(int) / size_of(int) {
				return .Out_Of_Memory
			}
			raw := tape.alloc_exact(cols * size_of(int), align_of(int), allocator) or_return
			m.widths = ([^]int)(raw_data(raw))[:cols]
		}
		if no_header {
			runtime.mem_zero(raw_data(m.widths), cols * size_of(int))
		} else {
			headers := grid.headers[:]
			for c in 0 ..< cols {
				m.widths[c] = headers[c].width
			}
		}
	}

	#assert(size_of(u8) == size_of(bool))
	if cols <= METRIC_STACK_COLS {
		m.right = m.right_buf[:cols]
		runtime.mem_zero(raw_data(m.right), cols)
	} else {
		raw, err := tape.alloc_exact(cols, 1, allocator, zero = true)
		if err != nil {
			column_metrics_drop(m)
			return err
		}
		m.right = ([^]bool)(raw_data(raw))[:cols]
	}
	states := transmute([]u8)m.right
	cells := raw_data(grid.cells)

	// Bitwise OR over `Cell_Kind` (`Empty=0, Numeric=1, Text=2`) yields `1` iff column has >= 1 numeric and 0 text cells.
	scan_metrics :: #force_inline proc "contextless" (
		cells: [^]Cell_Span, rows, cols: int, widths: [^]int, states: []u8, right: []bool, min_left, min_right: int, $WANT_WIDTHS: bool,
	) #no_bounds_check {
		for r in 0 ..< rows {
			row := cells[r * cols:]
			for c in 0 ..< cols {
				cell := row[c]
				when WANT_WIDTHS {
					if cell.width > widths[c] {
						widths[c] = cell.width
					}
				}
				states[c] |= u8(cell.kind)
			}
		}
		for c in 0 ..< cols {
			is_right := states[c] == u8(Cell_Kind.Numeric)
			right[c] = is_right
			when WANT_WIDTHS {
				widths[c] = max(widths[c], min_right if is_right else min_left)
			}
		}
	}
	if want_widths {
		scan_metrics(cells, grid.rows, cols, raw_data(m.widths), states, m.right, min_left, min_right, true)
	} else {
		scan_metrics(cells, grid.rows, cols, nil, states, m.right, min_left, min_right, false)
	}
	return nil
}

@(private = "file")
ELLIPSIS_STR :: "\xE2\x80\xA6" // U+2026 HORIZONTAL ELLIPSIS (display width 1)
@(private = "file")
ANSI_RESET :: "\x1b[0m"
@(private = "file")
ANSI_HEADER :: "\x1b[1;36m"
@(private = "file")
ANSI_DIM :: "\x1b[2m"
@(private = "file")
ANSI_NUM :: "\x1b[36m"
@(private = "file")
ANSI_BOOL :: "\x1b[33m"

// Shrinks the widest columns proportionally (water-filling) until the rendered table fits `max_width`.
@(private = "file", cold)
fit_widths_to_max :: #force_no_inline proc "contextless" (widths: []int, right: []bool, max_width: int, is_markdown: bool) {
	floor_of :: #force_inline proc "contextless" (w: int, is_right: bool, avail, cols: int, is_markdown: bool) -> int {
		if is_markdown {
			return 4 if is_right else 3
		}
		return min(w, 3) if avail >= cols * 3 else 1
	}
	cols := len(widths)
	if max_width <= 0 || cols == 0 {
		return
	}
	overhead := (cols * 3 + 1) if is_markdown else ((cols - 1) * 2)
	sum := 0
	for w in widths { sum += w }
	if sum + overhead <= max_width {
		return
	}
	avail := max(max_width - overhead, cols)
	for sum > avail {
		mx := 0
		second_mx := 0
		mx_cnt := 0
		for w, c in widths {
			if w <= floor_of(w, right[c], avail, cols, is_markdown) { continue }
			if w > mx {
				second_mx = mx
				mx = w
				mx_cnt = 1
			} else if w == mx {
				mx_cnt += 1
			} else if w > second_mx {
				second_mx = w
			}
		}
		if mx_cnt == 0 {
			break
		}
		// Compute max floor among shrinkable columns currently at `mx` so we never dip below any column's floor.
		target := second_mx
		for w, c in widths {
			floor_w := floor_of(w, right[c], avail, cols, is_markdown)
			if w != mx || w <= floor_w { continue }
			if floor_w > target { target = floor_w }
		}
		excess := sum - avail
		step := mx - target
		if step <= 0 {
			break
		}
		if step * mx_cnt <= excess {
			for &w, c in widths {
				if w == mx && w > floor_of(w, right[c], avail, cols, is_markdown) {
					w = target
				}
			}
			sum -= step * mx_cnt
		} else {
			q := excess / mx_cnt
			rem := excess % mx_cnt
			for &w, c in widths {
				if w != mx || w <= floor_of(w, right[c], avail, cols, is_markdown) { continue }
				drop := q + (1 if rem > 0 else 0)
				if rem > 0 { rem -= 1 }
				w -= drop
				sum -= drop
			}
		}
	}
}

@(private = "file", cold, require_results)
cell_ansi_prefix :: proc "contextless" (text: string, kind: Cell_Kind, is_header: bool) -> string {
	if is_header { return ANSI_HEADER }
	switch kind {
	case .Numeric: return ANSI_NUM
	case .Empty:   return ANSI_DIM if len(text) > 0 else ""
	case .Text:    return ANSI_BOOL if (text == "true" || text == "false") else ""
	}
	return ""
}

@(private = "file", cold)
emit_cell_styled :: #force_no_inline proc(
	out: ^write.Out,
	buf: []u8,
	cell: Cell_Span,
	col_w: int,
	align_right, pad_trailing, has_prefix, color, is_header: bool,
	$PREFIX: string,
	$SUFFIX: u8,
) -> bool {
	if out.err != nil { return false }
	raw := string(buf[cell.lo:][:cell.n])
	text := raw
	add_ell := false
	vis_w := cell.width
	if cell.width > col_w {
		text, add_ell, vis_w = truncate_cell_utf8(raw, col_w)
	}
	pad := max(col_w - vis_w, 0)
	if has_prefix { put_str(out, PREFIX) }
	if align_right && pad > 0 { put_repeat_fill(out, FILL_SPACES, pad) }
	ansi := cell_ansi_prefix(raw, cell.kind, is_header) if color else ""
	if len(ansi) > 0 { put_str(out, ansi) }
	if len(text) > 0 { put_str(out, text) }
	if add_ell { put_str(out, ELLIPSIS_STR) }
	if len(ansi) > 0 { put_str(out, ANSI_RESET) }
	if !align_right && pad_trailing && pad > 0 { put_repeat_fill(out, FILL_SPACES, pad) }
	when SUFFIX != 0 { write.put_byte(out, SUFFIX) }
	return out.err == nil
}

@(private = "file", require_results)
emit_plain_table :: proc(out: ^write.Out, grid: ^Render_Grid, opts: Options, allocator: runtime.Allocator) -> write.Error {
	metrics: Column_Metrics
	min_w := 1 if (!opts.compact && !opts.no_header) else 0
	if merr := column_metrics_compute(&metrics, grid, opts.no_header, true, min_w, min_w, allocator); merr != nil {
		return merr
	}
	defer column_metrics_drop(&metrics)
	if opts.color || opts.max_width > 0 {
		return emit_plain_table_body(out, grid, &metrics, opts, true)
	}
	return emit_plain_table_body(out, grid, &metrics, opts, false)
}

@(private = "file", require_results)
emit_plain_table_body :: proc(out: ^write.Out, grid: ^Render_Grid, metrics: ^Column_Metrics, opts: Options, $STYLED: bool) -> write.Error {
	cols := len(grid.headers)
	when STYLED {
		if opts.max_width > 0 {
			fit_widths_to_max(metrics.widths, metrics.right, opts.max_width, false)
		}
	}
	if !opts.no_header {
		emit_plain_row(out, grid.text_buf[:], grid.headers[:], metrics.widths, metrics.right, true, opts.color, STYLED)
		if !opts.compact {
			when STYLED {
				if opts.color { put_str(out, ANSI_DIM) }
			}
			for c in 0 ..< cols {
				if out.err != nil {
					return out.err
				}
				if c > 0 {
					put_str(out, COLUMN_GAP_STR)
				}
				put_repeat_fill(out, FILL_DASHES, metrics.widths[c])
			}
			when STYLED {
				if opts.color { put_str(out, ANSI_RESET) }
			}
			write.put_byte(out, '\n')
		}
	}
	for r in 0 ..< grid.rows {
		if out.err != nil {
			return out.err
		}
		emit_plain_row(out, grid.text_buf[:], grid.cells[r * cols:][:cols], metrics.widths, metrics.right, false, opts.color, STYLED)
	}
	return out.err
}

// Writes `[prefix][leading spaces][cell][trailing spaces][suffix]` in one buffer check when within `ROOM_MAX - 8`.
// Invariant: `cell` lies within `buf`.
@(private = "file")
emit_cell_padded :: #force_inline proc(
	out: ^write.Out, buf: []u8, cell: Cell_Span, pad: int, align_right, pad_trailing, has_prefix: bool, $PREFIX: string, $SUFFIX: u8,
) -> bool #no_bounds_check {
	need_pad := pad if (align_right || pad_trailing) else 0
	prefix_n := len(PREFIX) if has_prefix else 0
	suffix_n := 1 when SUFFIX != 0 else 0
	if cell.n <= write.ROOM_MAX && need_pad <= write.ROOM_MAX && prefix_n + cell.n + need_pad + suffix_n <= write.ROOM_MAX - 8 {
		total := prefix_n + cell.n + need_pad + suffix_n
		if out.size - out.cursor < total + 8 {
			if write.room(out, total + 8) == nil || out.err != nil {
				return false
			}
		}
		p := out.buf[out.cursor:]
		if has_prefix {
			#assert(len(PREFIX) == 2)
			p[0], p[1] = PREFIX[0], PREFIX[1]
			p = p[2:]
		}
		if align_right && need_pad > 0 {
			p = fill_bytes_slop(p, FILL_SPACES, need_pad)
		}
		if cell.n > 0 {
			kernel.copy_short(p, raw_data(buf)[cell.lo:], cell.n)
			p = p[cell.n:]
		}
		if !align_right && need_pad > 0 {
			p = fill_bytes_slop(p, FILL_SPACES, need_pad)
		}
		when SUFFIX != 0 {
			p[0] = SUFFIX
		}
		out.cursor += total
		return true
	}
	if out.err != nil {
		return false
	}
	if has_prefix {
		put_str(out, PREFIX)
	}
	put_padded_cell(out, string(buf[cell.lo:][:cell.n]), pad, align_right, pad_trailing)
	when SUFFIX != 0 {
		write.put_byte(out, SUFFIX)
	}
	return out.err == nil
}

// Invariant: `len(widths) >= len(cells)`, `len(right) >= len(cells)`, and every `Cell_Span` in `cells` lies in `buf`.
@(private = "file")
emit_plain_row :: proc(out: ^write.Out, buf: []u8, cells: []Cell_Span, widths: []int, right: []bool, is_header, color: bool, $STYLED: bool) #no_bounds_check {
	if out.err != nil {
		return
	}
	// Skip empty trailing cells so left-aligned rows emit no trailing spaces.
	last_visible := -1
	#reverse for cell, c in cells {
		if cell.n > 0 {
			last_visible = c
			break
		}
	}
	if last_visible < 0 {
		write.put_byte(out, '\n')
		return
	}
	for c in 0 ..= last_visible {
		cell := cells[c]
		align_right := right[c] && (is_header || cell.kind == .Numeric)
		ok: bool
		when STYLED {
			ok = emit_cell_styled(out, buf, cell, widths[c], align_right, c < last_visible, c > 0, color, is_header, COLUMN_GAP_STR, 0)
		} else {
			pad := max(widths[c] - cell.width, 0)
			ok = emit_cell_padded(out, buf, cell, pad, align_right, c < last_visible, c > 0, COLUMN_GAP_STR, 0)
		}
		if !ok {
			return
		}
	}
	write.put_byte(out, '\n')
}

@(private = "file", cold)
emit_markdown_row_truncated :: #force_no_inline proc(out: ^write.Out, buf: []u8, cells: []Cell_Span, widths: []int, right: []bool) #no_bounds_check {
	if out.err != nil { return }
	for cell, c in cells {
		if !emit_cell_styled(out, buf, cell, widths[c], right[c], true, true, false, false, "| ", ' ') {
			return
		}
	}
	put_str(out, "|\n")
}

@(private = "file")
emit_markdown_divider :: proc(out: ^write.Out, metrics: ^Column_Metrics, cols: int, compact: bool) {
	for c in 0 ..< cols {
		if out.err != nil { return }
		is_right := metrics.right[c]
		if compact {
			put_str(out, "| ---: " if is_right else "| --- ")
		} else {
			put_str(out, "| ")
			if is_right {
				put_repeat_fill(out, FILL_DASHES, max(metrics.widths[c] - 1, 3))
				write.put_byte(out, ':')
			} else {
				put_repeat_fill(out, FILL_DASHES, max(metrics.widths[c], 3))
			}
			write.put_byte(out, ' ')
		}
	}
	put_str(out, "|\n")
}

@(private = "file", cold, require_results)
emit_markdown_table_truncated :: #force_no_inline proc(out: ^write.Out, grid: ^Render_Grid, metrics: ^Column_Metrics, opts: Options) -> write.Error {
	cols := len(grid.headers)
	fit_widths_to_max(metrics.widths, metrics.right, opts.max_width, true)
	emit_markdown_row_truncated(out, grid.text_buf[:], grid.headers[:], metrics.widths, metrics.right)
	emit_markdown_divider(out, metrics, cols, false)
	for r in 0 ..< grid.rows {
		if out.err != nil { return out.err }
		emit_markdown_row_truncated(out, grid.text_buf[:], grid.cells[r * cols:][:cols], metrics.widths, metrics.right)
	}
	return out.err
}

@(private = "file", require_results)
emit_markdown_table :: proc(out: ^write.Out, grid: ^Render_Grid, opts: Options, allocator: runtime.Allocator) -> write.Error {
	cols := len(grid.headers)
	metrics: Column_Metrics
	// GFM divider cells use at least 3 dashes (`---`, or `---:` = 4 chars for right-aligned columns).
	if merr := column_metrics_compute(&metrics, grid, false, !opts.compact, 3, 4, allocator); merr != nil {
		return merr
	}
	defer column_metrics_drop(&metrics)
	if opts.max_width > 0 && !opts.compact {
		return emit_markdown_table_truncated(out, grid, &metrics, opts)
	}

	emit_markdown_row(out, grid.text_buf[:], grid.headers[:], metrics.widths, metrics.right, opts.compact)
	emit_markdown_divider(out, &metrics, cols, opts.compact)

	for r in 0 ..< grid.rows {
		if out.err != nil {
			return out.err
		}
		emit_markdown_row(out, grid.text_buf[:], grid.cells[r * cols:][:cols], metrics.widths, metrics.right, opts.compact)
	}
	return out.err
}

// Invariant: when `!compact`, `len(widths) >= len(cells)` and `len(right) >= len(cells)`; every `Cell_Span` lies in `buf`.
@(private = "file")
emit_markdown_row :: proc(out: ^write.Out, buf: []u8, cells: []Cell_Span, widths: []int, right: []bool, compact: bool) #no_bounds_check {
	if out.err != nil {
		return
	}
	if compact {
		for cell in cells {
			if !emit_cell_padded(out, buf, cell, 0, false, false, true, "| ", ' ') {
				return
			}
		}
	} else {
		for cell, c in cells {
			if !emit_cell_padded(out, buf, cell, max(widths[c] - cell.width, 0), right[c], true, true, "| ", ' ') {
				return
			}
		}
	}
	put_str(out, "|\n")
}

@(private = "file")
put_str :: #force_inline proc(out: ^write.Out, s: string) {
	write.put(out, transmute([]u8)s)
}

// Writes `n` repeated bytes from `fill` at `p`. Invariant: caller guarantees `>= n + 8` writable bytes at `p`.
@(private = "file")
fill_bytes_slop :: #force_inline proc "contextless" (p: [^]u8, fill: u64, n: int) -> [^]u8 #no_bounds_check {
	for k := 0; k < n; k += 8 {
		intrinsics.unaligned_store((^u64)(p[k:]), fill)
	}
	return p[n:]
}

@(private = "file", cold)
put_padded_cell :: #force_no_inline proc(out: ^write.Out, s: string, pad: int, align_right, pad_trailing: bool) {
	if align_right && pad > 0 {
		put_repeat_fill(out, FILL_SPACES, pad)
	}
	put_str(out, s)
	if !align_right && pad_trailing && pad > 0 {
		put_repeat_fill(out, FILL_SPACES, pad)
	}
}

@(private = "file")
put_repeat_fill :: proc(out: ^write.Out, fill: u64, n: int) #no_bounds_check {
	for left := n; left > 0 && out.err == nil; {
		k := min(left, write.ROOM_MAX - 8)
		p := write.room(out, k + 8)
		if out.err != nil || p == nil {
			return
		}
		_ = fill_bytes_slop(p, fill, k)
		out.cursor += k
		left -= k
	}
}

// Stably sorts `Key_Span` or structs carrying `.span: Key_Span` by their byte slice inside `buf`.
// Invariant: every `Key_Span` in `items` lies within `buf`.
@(private)
sort_spans :: proc(items: []$T, buf: []u8) #no_bounds_check {
	less :: proc(a, b: T, user: rawptr) -> bool #no_bounds_check {
		bp := (^[]u8)(user)^
		when T == Key_Span { sa, sb := a, b } else { sa, sb := a.span, b.span }
		return string(bp[sa.lo:][:sa.n]) < string(bp[sb.lo:][:sb.n])
	}
	b := buf
	base_sort.by_with_data(items, less, &b, stable = true)
}
