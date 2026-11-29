package render

import "base:runtime"
import "core:io"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Plain-text aligned table and GitHub-Flavored Markdown pipe-table renderers over `tape.Document`.

// Options controlling table and Markdown rendering.
Options :: struct {
	node:      tape.Node_Index,
	sort_keys: bool,
	compact:   bool,
	no_header: bool, // plain-text tables only; ignored by Markdown
}

// Writes `doc` as an aligned plain-text table into a buffer owned by the caller.
@(require_results)
write_table :: proc(doc: ^tape.Document, opts := Options{}, allocator := context.allocator) -> (text: []u8, err: write.Error) {
	return render_doc({}, doc, .Table, opts, allocator)
}

// Streams `doc` as an aligned plain-text table into `sink`.
@(require_results)
write_table_to :: proc(sink: io.Writer, doc: ^tape.Document, opts := Options{}, allocator := context.allocator) -> write.Error {
	return render_doc_to(sink, doc, .Table, opts, allocator)
}

// Writes a batch of record documents as one unified aligned plain-text table into a buffer owned by the caller.
@(require_results)
write_table_docs :: proc(docs: []tape.Document, opts := Options{}, allocator := context.allocator) -> (text: []u8, err: write.Error) {
	return render_docs(docs, .Table, opts, allocator)
}

// Writes `doc` as a GitHub-Flavored Markdown pipe table into a buffer owned by the caller.
@(require_results)
write_markdown :: proc(doc: ^tape.Document, opts := Options{}, allocator := context.allocator) -> (text: []u8, err: write.Error) {
	return render_doc({}, doc, .Markdown, opts, allocator)
}

// Streams `doc` as a GitHub-Flavored Markdown pipe table into `sink`.
@(require_results)
write_markdown_to :: proc(sink: io.Writer, doc: ^tape.Document, opts := Options{}, allocator := context.allocator) -> write.Error {
	return render_doc_to(sink, doc, .Markdown, opts, allocator)
}

// Writes a batch of record documents as one unified GitHub-Flavored Markdown pipe table into a buffer owned by the caller.
@(require_results)
write_markdown_docs :: proc(docs: []tape.Document, opts := Options{}, allocator := context.allocator) -> (text: []u8, err: write.Error) {
	return render_docs(docs, .Markdown, opts, allocator)
}

@(private)
Mode :: enum u8 {
	Table,
	Markdown,
}

@(private)
Cell_Kind :: enum u8 {
	Text,
	Numeric,
	Empty, // absent or null; ignored by auto numeric-column detection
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

@(private)
Key_Span :: struct {
	lo, n: int,
}

@(private = "file")
COLUMN_GAP :: 2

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
render_doc_to :: proc(sink: io.Writer, doc: ^tape.Document, mode: Mode, opts: Options, allocator: runtime.Allocator) -> write.Error {
	if sink.procedure == nil {
		return tape.Bad_Option{"sink"}
	}
	_, err := render_doc(sink, doc, mode, opts, allocator)
	return err
}

@(private = "file", require_results)
render_docs :: proc(docs: []tape.Document, mode: Mode, opts: Options, allocator: runtime.Allocator) -> (text: []u8, err: write.Error) {
	if allocator.procedure == nil {
		return nil, .Out_Of_Memory
	}
	grid: Render_Grid
	defer grid_destroy(&grid)
	grid_build_docs(&grid, docs, mode, opts, allocator) or_return
	return render_grid_emit(&grid, mode, opts, {}, allocator)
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
@(private = "file", require_results)
column_metrics_compute :: proc(
	m: ^Column_Metrics,
	grid: ^Render_Grid,
	no_header, want_widths: bool,
	min_left, min_right: int,
	allocator: runtime.Allocator,
) -> runtime.Allocator_Error {
	m^ = {allocator = allocator}
	cols := len(grid.headers)

	if want_widths {
		if cols <= METRIC_STACK_COLS {
			m.widths = m.widths_buf[:cols]
		} else {
			if cols > max(int) / size_of(int) {
				return .Out_Of_Memory
			}
			raw := alloc_bytes(cols * size_of(int), align_of(int), allocator) or_return
			m.widths = ([^]int)(raw_data(raw))[:cols]
		}
		for c in 0 ..< cols {
			m.widths[c] = 0 if no_header else grid.headers[c].width
		}
	}

	Col_State :: enum u8 { Empty, Numeric, Mixed }
	#assert(size_of(Col_State) == size_of(bool))
	if cols <= METRIC_STACK_COLS {
		m.right = m.right_buf[:cols]
	} else {
		raw, err := alloc_bytes(cols, 1, allocator)
		if err != nil {
			column_metrics_drop(m)
			return err
		}
		m.right = ([^]bool)(raw_data(raw))[:cols]
		runtime.mem_zero(raw_data(m.right), cols)
	}
	states := transmute([]Col_State)m.right

	if grid.rows > 0 {
		for r in 0 ..< grid.rows {
			for cell, c in grid.cells[r * cols:][:cols] {
				if want_widths && cell.width > m.widths[c] {
					m.widths[c] = cell.width
				}
				if cell.kind == .Numeric {
					if states[c] == .Empty {
						states[c] = .Numeric
					}
				} else if cell.kind == .Text {
					states[c] = .Mixed
				}
			}
		}
	}

	for c in 0 ..< cols {
		is_right := states[c] == .Numeric
		m.right[c] = is_right
		if want_widths {
			m.widths[c] = max(m.widths[c], min_right if is_right else min_left)
		}
	}
	return nil
}

@(private = "file", require_results)
emit_plain_table :: proc(out: ^write.Out, grid: ^Render_Grid, opts: Options, allocator: runtime.Allocator) -> write.Error {
	cols := len(grid.headers)
	metrics: Column_Metrics
	defer column_metrics_drop(&metrics)
	min_w := 1 if (!opts.compact && !opts.no_header) else 0
	if merr := column_metrics_compute(&metrics, grid, opts.no_header, true, min_w, min_w, allocator); merr != nil {
		return merr
	}
	if !opts.no_header {
		emit_plain_row(out, grid.text_buf[:], grid.headers[:], metrics.widths, metrics.right, true)
		if !opts.compact {
			for c in 0 ..< cols {
				if out.err != nil {
					return out.err
				}
				if c > 0 {
					put_spaces(out, COLUMN_GAP)
				}
				put_repeat_byte(out, '-', metrics.widths[c])
			}
			write.put_byte(out, '\n')
		}
	}
	for r in 0 ..< grid.rows {
		if out.err != nil {
			return out.err
		}
		emit_plain_row(out, grid.text_buf[:], grid.cells[r * cols:][:cols], metrics.widths, metrics.right, false)
	}
	return out.err
}

@(private = "file")
emit_plain_row :: proc(out: ^write.Out, buf: []u8, cells: []Cell_Span, widths: []int, right: []bool, is_header: bool) {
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
		if out.err != nil {
			return
		}
		if c > 0 {
			put_spaces(out, COLUMN_GAP)
		}
		cell := cells[c]
		align_right := right[c] && (is_header || cell.kind == .Numeric)
		put_padded_cell(out, string(buf[cell.lo:][:cell.n]), max(widths[c] - cell.width, 0), align_right, c < last_visible)
	}
	write.put_byte(out, '\n')
}

@(private = "file", require_results)
emit_markdown_table :: proc(out: ^write.Out, grid: ^Render_Grid, opts: Options, allocator: runtime.Allocator) -> write.Error {
	cols := len(grid.headers)
	metrics: Column_Metrics
	defer column_metrics_drop(&metrics)
	// GFM divider cells use at least 3 dashes (`---`, or `---:` = 4 chars for right-aligned columns).
	if merr := column_metrics_compute(&metrics, grid, false, !opts.compact, 3, 4, allocator); merr != nil {
		return merr
	}

	emit_markdown_row(out, grid.text_buf[:], grid.headers[:], metrics.widths, metrics.right, opts.compact)
	if out.err != nil {
		return out.err
	}
	for c in 0 ..< cols {
		if out.err != nil {
			return out.err
		}
		is_right := metrics.right[c]
		if opts.compact {
			put_str(out, "| ---: " if is_right else "| --- ")
		} else {
			put_str(out, "| ")
			if is_right {
				put_repeat_byte(out, '-', max(metrics.widths[c] - 1, 3))
				write.put_byte(out, ':')
			} else {
				put_repeat_byte(out, '-', max(metrics.widths[c], 3))
			}
			write.put_byte(out, ' ')
		}
	}
	put_str(out, "|\n")

	for r in 0 ..< grid.rows {
		if out.err != nil {
			return out.err
		}
		emit_markdown_row(out, grid.text_buf[:], grid.cells[r * cols:][:cols], metrics.widths, metrics.right, opts.compact)
	}
	return out.err
}

@(private = "file")
emit_markdown_row :: proc(out: ^write.Out, buf: []u8, cells: []Cell_Span, widths: []int, right: []bool, compact: bool) {
	if compact {
		for cell in cells {
			if out.err != nil {
				return
			}
			put_str(out, "| ")
			put_str(out, string(buf[cell.lo:][:cell.n]))
			write.put_byte(out, ' ')
		}
	} else {
		for cell, c in cells {
			if out.err != nil {
				return
			}
			put_str(out, "| ")
			put_padded_cell(out, string(buf[cell.lo:][:cell.n]), max(widths[c] - cell.width, 0), right[c], true)
			write.put_byte(out, ' ')
		}
	}
	put_str(out, "|\n")
}

@(private = "file")
put_str :: #force_inline proc(out: ^write.Out, s: string) {
	write.put(out, transmute([]u8)s)
}

@(private = "file")
put_spaces :: #force_inline proc(out: ^write.Out, n: int) {
	if n > 0 {
		put_repeat_byte(out, ' ', n)
	}
}

@(private = "file")
put_padded_cell :: #force_inline proc(out: ^write.Out, s: string, pad: int, align_right, pad_trailing: bool) {
	if align_right {
		put_spaces(out, pad)
	}
	put_str(out, s)
	if !align_right && pad_trailing {
		put_spaces(out, pad)
	}
}

@(private = "file")
put_repeat_byte :: proc(out: ^write.Out, ch: u8, n: int) {
	for left := n; left > 0 && out.err == nil; {
		k := min(left, write.ROOM_MAX)
		p := write.room(out, k)
		runtime.memset(p, i32(ch), k)
		out.cursor += k
		left -= k
	}
}

// Allocates `size` uninitialized bytes, returning `.Out_Of_Memory` if `allocator` yields fewer.
@(private, require_results)
alloc_bytes :: proc(size, align: int, allocator: runtime.Allocator) -> ([]u8, runtime.Allocator_Error) {
	raw, err := runtime.mem_alloc_non_zeroed(size, align, allocator)
	if err == nil && (raw_data(raw) == nil || len(raw) < size) {
		if raw_data(raw) != nil {
			runtime.mem_free_with_size(raw_data(raw), len(raw), allocator)
		}
		return nil, .Out_Of_Memory
	}
	return raw, err
}

// Stable sort over `Key_Span` or structs carrying `.span: Key_Span`: binary insertion sort for `<= 32` items,
// iterative bottom-up merge sort for larger slices.
@(private, require_results)
sort_spans :: proc(items: []$T, buf: []u8, allocator: runtime.Allocator) -> runtime.Allocator_Error {
	span_str :: #force_inline proc "contextless" (buf: []u8, item: T) -> string {
		when T == Key_Span { s := item } else { s := item.span }
		return string(buf[s.lo:][:s.n])
	}
	insertion_sort :: proc "contextless" (slice: []T, buf: []u8) {
		for i in 1 ..< len(slice) {
			cur := slice[i]
			cur_s := span_str(buf, cur)
			lo, hi := 0, i
			for lo < hi {
				mid := lo + (hi - lo) >> 1
				if cur_s < span_str(buf, slice[mid]) { hi = mid } else { lo = mid + 1 }
			}
			for j := i; j > lo; j -= 1 {
				slice[j] = slice[j - 1]
			}
			slice[lo] = cur
		}
	}

	RUN :: 32
	n := len(items)
	if n <= RUN {
		insertion_sort(items, buf)
		return nil
	}
	if n > max(int) / size_of(T) {
		return .Out_Of_Memory
	}
	raw := alloc_bytes(n * size_of(T), align_of(T), allocator) or_return
	defer runtime.mem_free_with_size(raw_data(raw), n * size_of(T), allocator)

	for lo := 0; lo < n; lo += RUN {
		insertion_sort(items[lo:min(lo + RUN, n)], buf)
	}
	src, dst := items, ([^]T)(raw_data(raw))[:n]
	for width := RUN; width < n; width *= 2 {
		for lo := 0; lo < n; lo += 2 * width {
			mid, hi := min(lo + width, n), min(lo + 2 * width, n)
			i, j, k := lo, mid, lo
			for i < mid && j < hi {
				if span_str(buf, src[j]) < span_str(buf, src[i]) {
					dst[k] = src[j]
					j += 1
				} else {
					dst[k] = src[i]
					i += 1
				}
				k += 1
			}
			copy(dst[k:], src[i:mid] if i < mid else src[j:hi])
		}
		src, dst = dst, src
	}
	if raw_data(src) != raw_data(items) {
		copy(items, src)
	}
	return nil
}
