package engine

import "stury:formats/dsv"
import "stury:lib/base/kernel"

// Pure, zero-I/O incremental record and batch framing over caller-owned buffers.
// Resumable across arbitrary refill chunk sizes in O(N) total time without rescanning
// already-examined bytes.

Stream_Frame_Kind :: enum u8 {
	None,
	Lines,       // LF-delimited (JSON/JSONC/JSON5)
	Seq,         // 0x1E-delimited (JSON/JSONC/JSON5)
	Json_Values, // whitespace-delimited top-level JSON values (strict JSON on pipe)
	Dsv_Lines,   // CSV/TSV/Plain rows with optional header & RFC 4180 quotes
}

Frame_Status :: enum u8 {
	Need_More, // incomplete record/batch in `buf`; caller consumes `consume` bytes (if > 0), refills, and retries
	Ready,     // `buf[lo:hi]` is complete; caller consumes `consume` bytes
	Eof,       // no more records (`eof == true` and buffer drained)
}

Frame_Options :: struct {
	delim:       u8,   // DSV delimiter (0 = format default: '\t' for .Tsv, ',' for .Csv/.Plain)
	comment:     u8,   // DSV comment lead byte (0 = none)
	lazy_quotes: bool, // CSV `.Bare_Quote` tolerance
}

Record_Framer :: struct {
	scan_pos:   int,  // resume offset inside current unread buffer
	line:       i64,  // 0-based physical newline count
	col:        i64,  // 0-based column on current line
	start_line: i64,
	start_col:  i64,
	active:     bool,
	in_str:     bool, // JSON string or CSV quoted field
	esc:        bool, // JSON `\` escape or CSV pending `"` check for `""`
	at_start:   bool, // CSV `at_field_start`
	is_comment: bool, // DSV comment line
	depth:      int,  // JSON `{`/`[` nesting depth
	val_kind:   u8,   // 0=none, 1=container, 2=string, 3=primitive
}

Record_Frame :: struct {
	status:     Frame_Status,
	lo, hi:     int,
	consume:    int,
	had_delim:  bool, // .Lines: saw LF; .Seq: started with 0x1e; .Json_Values/.Dsv_Lines: true
	start_line: i64,
	start_col:  i64,
}

@(private = "file")
RS_BYTE :: u8(0x1e)

@(require_results)
stream_frame_kind :: proc "contextless" (e: Format_Entry, fr: Framing, is_pipe: bool) -> Stream_Frame_Kind {
	if .Tabular_Header in e.caps && (fr == .Lines || fr == .Single) && is_pipe {
		return .Dsv_Lines
	}
	if fr == .Lines && .Parallel_Lines in e.caps && .Tabular_Header not_in e.caps {
		return .Lines
	}
	if fr == .Seq && .Parallel_Seq in e.caps {
		return .Seq
	}
	if fr == .Single && is_pipe && .Stream_Json_Values in e.caps {
		return .Json_Values
	}
	return .None
}

// Extracts one complete record from `buf`.
// - `.Lines`: strips trailing `\r` before `\n` (leaves trailing bytes untouched at EOF without `\n`).
// - `.Seq`: strips leading `0x1e`, collapses consecutive `0x1e` (preserving one across refills so
//   `had_delim` stays true), and stops before the next `0x1e`.
// - `.Json_Values`: consumes leading ASCII whitespace immediately (including on `.Need_More`), tracks
//   0-based line/column positions, and emits one top-level JSON value (or truncated tail at EOF).
// - `.Dsv_Lines`: returns one complete row including its trailing `\n` (or `\r\n`) when present,
//   respecting `#`-style comment lines and RFC 4180 quotes with doubled `""` for CSV.
@(require_results)
next_record_span :: proc "contextless" (
	buf: []u8,
	eof: bool,
	kind: Stream_Frame_Kind,
	spec: Spec,
	opts: Frame_Options,
	st: ^Record_Framer,
) -> Record_Frame {
	local_st: Record_Framer
	f := st if st != nil else &local_st
	switch kind {
	case .Lines:
		return next_lines_span(buf, eof, f)
	case .Seq:
		return next_seq_span(buf, eof, f)
	case .Json_Values:
		return next_json_value_span(buf, eof, f)
	case .Dsv_Lines:
		return next_dsv_span(buf, eof, spec, opts, f)
	case .None:
		if len(buf) == 0 {
			return {status = .Eof if eof else .Need_More}
		}
		if eof {
			return {status = .Ready, lo = 0, hi = len(buf), consume = len(buf)}
		}
		return {status = .Need_More}
	}
	return {status = .Eof if eof else .Need_More}
}

// Extracts a delimiter-aligned batch of complete records up to `target` bytes (or one oversized
// record when no complete record ends within `target`). Always returns `hi = consume` on `.Ready`
// (with `lo = 0` for line/seq/DSV batches, or the first non-whitespace byte for `.Json_Values` so
// `buf[lo]` matches `start_line`/`start_col`).
@(require_results)
next_record_batch :: proc "contextless" (
	buf: []u8,
	eof: bool,
	target: int,
	kind: Stream_Frame_Kind,
	spec: Spec,
	opts: Frame_Options,
	st: ^Record_Framer,
) -> Record_Frame {
	local_st: Record_Framer
	f := st if st != nil else &local_st
	switch kind {
	case .Lines:
		return next_lf_batch(buf, eof, target, f, false)
	case .Seq:
		return next_seq_batch(buf, eof, target, f)
	case .Json_Values:
		return next_json_values_batch(buf, eof, target, f)
	case .Dsv_Lines:
		if !dsv_is_csv(spec) {
			return next_lf_batch(buf, eof, target, f, true)
		}
		return next_csv_batch(buf, eof, target, spec, opts, f)
	case .None:
		if len(buf) == 0 {
			return {status = .Eof if eof else .Need_More}
		}
		if eof {
			return {status = .Ready, lo = 0, hi = len(buf), consume = len(buf)}
		}
		return {status = .Need_More}
	}
	return {status = .Eof if eof else .Need_More}
}

@(private = "file")
reset_framer_value :: #force_inline proc "contextless" (st: ^Record_Framer) {
	st.scan_pos = 0
	st.active = false
	st.in_str = false
	st.esc = false
	st.at_start = false
	st.is_comment = false
	st.depth = 0
	st.val_kind = 0
}

@(private = "file")
is_json_delim :: #force_inline proc "contextless" (c: u8) -> bool {
	return c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '{' || c == '[' || c == '"'
}

@(private = "file")
dsv_is_csv :: #force_inline proc "contextless" (spec: Spec) -> bool {
	s, ok := spec.(dsv.Spec)
	return ok && s == .Csv
}

@(private = "file")
dsv_effective_delim :: #force_inline proc "contextless" (spec: Spec, opts: Frame_Options) -> u8 {
	if opts.delim != 0 {
		return opts.delim
	}
	if s, ok := spec.(dsv.Spec); ok && s == .Tsv {
		return '\t'
	}
	return ','
}

@(private = "file")
next_lines_span :: proc "contextless" (buf: []u8, eof: bool, st: ^Record_Framer) -> Record_Frame {
	if len(buf) == 0 {
		return {status = .Eof if eof else .Need_More, start_line = st.line, start_col = st.col}
	}
	from := clamp(st.scan_pos, 0, len(buf))
	if rel := kernel.index_byte(buf[from:], '\n'); rel >= 0 {
		i := from + rel
		hi := i - 1 if (i > 0 && buf[i - 1] == '\r') else i
		sl := st.line
		st.line += 1
		st.col = 0
		st.scan_pos = 0
		return {status = .Ready, lo = 0, hi = hi, consume = i + 1, had_delim = true, start_line = sl, start_col = 0}
	}
	if eof {
		sl := st.line
		st.col += i64(len(buf))
		st.scan_pos = 0
		return {status = .Ready, lo = 0, hi = len(buf), consume = len(buf), had_delim = false, start_line = sl, start_col = 0}
	}
	st.scan_pos = len(buf)
	return {status = .Need_More, start_line = st.line, start_col = 0}
}

@(private = "file")
next_lf_batch :: proc "contextless" (buf: []u8, eof: bool, target: int, st: ^Record_Framer, always_delim: bool) -> Record_Frame {
	if len(buf) == 0 {
		return {status = .Eof if eof else .Need_More}
	}
	if eof {
		st.scan_pos = 0
		return {
			status    = .Ready,
			lo        = 0,
			hi        = len(buf),
			consume   = len(buf),
			had_delim = true if always_delim else (buf[len(buf) - 1] == '\n'),
		}
	}
	t := max(target, 1)
	win := min(len(buf), t)
	scan_pos := clamp(st.scan_pos, 0, len(buf))
	if scan_pos < win {
		if rel := kernel.last_index_byte(buf[scan_pos:win], '\n'); rel >= 0 {
			cut := scan_pos + rel + 1
			st.scan_pos = 0
			return {status = .Ready, lo = 0, hi = cut, consume = cut, had_delim = true}
		}
	}
	from := max(win, scan_pos)
	if from < len(buf) {
		if rel := kernel.index_byte(buf[from:], '\n'); rel >= 0 {
			cut := from + rel + 1
			st.scan_pos = 0
			return {status = .Ready, lo = 0, hi = cut, consume = cut, had_delim = true}
		}
	}
	st.scan_pos = len(buf)
	return {status = .Need_More}
}

@(private = "file")
next_seq_span :: proc "contextless" (buf: []u8, eof: bool, st: ^Record_Framer) -> Record_Frame {
	if len(buf) == 0 {
		return {status = .Eof if eof else .Need_More}
	}
	has_rs := buf[0] == RS_BYTE
	if has_rs {
		start := 1
		if st.scan_pos <= 1 {
			for start < len(buf) && buf[start] == RS_BYTE {
				start += 1
			}
			if start == len(buf) {
				if eof {
					st.scan_pos = 0
					return {status = .Eof, consume = len(buf)}
				}
				// Leave one trailing 0x1e unread so `had_delim` stays true across the refill boundary.
				st.scan_pos = 1
				return {status = .Need_More, consume = len(buf) - 1}
			}
		}
		from := max(start, clamp(st.scan_pos, 0, len(buf)))
		if from < len(buf) {
			if rel := kernel.index_byte(buf[from:], RS_BYTE); rel >= 0 {
				i := from + rel
				st.scan_pos = 0
				return {status = .Ready, lo = start, hi = i, consume = i, had_delim = true}
			}
		}
		if eof {
			st.scan_pos = 0
			return {status = .Ready, lo = start, hi = len(buf), consume = len(buf), had_delim = true}
		}
		drop := start - 1
		st.scan_pos = len(buf) - drop
		return {status = .Need_More, consume = drop}
	}
	from := clamp(st.scan_pos, 0, len(buf))
	if from < len(buf) {
		if rel := kernel.index_byte(buf[from:], RS_BYTE); rel >= 0 {
			i := from + rel
			st.scan_pos = 0
			return {status = .Ready, lo = 0, hi = i, consume = i, had_delim = false}
		}
	}
	if eof {
		st.scan_pos = 0
		return {status = .Ready, lo = 0, hi = len(buf), consume = len(buf), had_delim = false}
	}
	st.scan_pos = len(buf)
	return {status = .Need_More}
}

@(private = "file")
next_seq_batch :: proc "contextless" (buf: []u8, eof: bool, target: int, st: ^Record_Framer) -> Record_Frame {
	if len(buf) == 0 {
		return {status = .Eof if eof else .Need_More}
	}
	has_rs := buf[0] == RS_BYTE
	if eof {
		st.scan_pos = 0
		return {status = .Ready, lo = 0, hi = len(buf), consume = len(buf), had_delim = has_rs}
	}
	// Never split at index 0: each batch cut lands immediately before a `0x1e` at index >= 1.
	min_idx :: 1
	t := max(target, min_idx + 1)
	win := min(len(buf), t)
	scan_pos := clamp(st.scan_pos, min_idx, max(min_idx, len(buf)))
	if scan_pos < win {
		if rel := kernel.last_index_byte(buf[scan_pos:win], RS_BYTE); rel >= 0 {
			cut := scan_pos + rel
			st.scan_pos = 0
			return {status = .Ready, lo = 0, hi = cut, consume = cut, had_delim = has_rs}
		}
	}
	from := max(win, scan_pos)
	if from < len(buf) {
		if rel := kernel.index_byte(buf[from:], RS_BYTE); rel >= 0 {
			cut := from + rel
			st.scan_pos = 0
			return {status = .Ready, lo = 0, hi = cut, consume = cut, had_delim = has_rs}
		}
	}
	st.scan_pos = max(min_idx, len(buf))
	return {status = .Need_More}
}

@(private = "file")
next_json_value_span :: proc "contextless" (buf: []u8, eof: bool, st: ^Record_Framer) -> Record_Frame {
	lo := 0
	if !st.active {
		ws := 0
		for ws < len(buf) {
			c := buf[ws]
			if c == ' ' || c == '\t' || c == '\r' {
				st.col += 1
				ws += 1
			} else if c == '\n' {
				st.line += 1
				st.col = 0
				ws += 1
			} else {
				break
			}
		}
		if ws == len(buf) {
			return {status = .Eof if eof else .Need_More, consume = ws, start_line = st.line, start_col = st.col}
		}
		lo = ws
		st.start_line = st.line
		st.start_col = st.col
		first := buf[lo]
		switch first {
		case '{', '[':
			st.active = true
			st.val_kind = 1
			st.depth = 0
			st.in_str = false
			st.esc = false
			st.scan_pos = lo
		case '"':
			st.active = true
			st.val_kind = 2
			st.esc = false
			st.col += 1
			st.scan_pos = lo + 1
		case '}', ']', ':', ',':
			st.col += 1
			sl, sc := st.start_line, st.start_col
			reset_framer_value(st)
			return {status = .Ready, lo = lo, hi = lo + 1, consume = lo + 1, had_delim = true, start_line = sl, start_col = sc}
		case:
			st.active = true
			st.val_kind = 3
			st.col += 1
			st.scan_pos = lo + 1
		}
	} else if len(buf) == 0 {
		if eof {
			reset_framer_value(st)
			return {status = .Eof, start_line = st.line, start_col = st.col}
		}
		return {status = .Need_More, start_line = st.start_line, start_col = st.start_col}
	}

	pos := clamp(st.scan_pos, lo, len(buf))
	switch st.val_kind {
	case 1: // container
		for pos < len(buf) {
			c := buf[pos]
			pos += 1
			if c == '\n' {
				st.line += 1
				st.col = 0
			} else {
				st.col += 1
			}
			if st.in_str {
				if st.esc {
					st.esc = false
				} else if c == '\\' {
					st.esc = true
				} else if c == '"' {
					st.in_str = false
				}
			} else {
				switch c {
				case '"':
					st.in_str = true
				case '{', '[':
					st.depth += 1
				case '}', ']':
					st.depth -= 1
					if st.depth == 0 {
						sl, sc := st.start_line, st.start_col
						reset_framer_value(st)
						return {status = .Ready, lo = lo, hi = pos, consume = pos, had_delim = true, start_line = sl, start_col = sc}
					}
				}
			}
		}
	case 2: // string
		for pos < len(buf) {
			c := buf[pos]
			pos += 1
			if c == '\n' {
				st.line += 1
				st.col = 0
			} else {
				st.col += 1
			}
			if st.esc {
				st.esc = false
			} else if c == '\\' {
				st.esc = true
			} else if c == '"' {
				sl, sc := st.start_line, st.start_col
				reset_framer_value(st)
				return {status = .Ready, lo = lo, hi = pos, consume = pos, had_delim = true, start_line = sl, start_col = sc}
			}
		}
	case 3: // primitive
		for pos < len(buf) {
			c := buf[pos]
			if is_json_delim(c) {
				sl, sc := st.start_line, st.start_col
				reset_framer_value(st)
				return {status = .Ready, lo = lo, hi = pos, consume = pos, had_delim = true, start_line = sl, start_col = sc}
			}
			st.col += 1
			pos += 1
		}
	}

	if eof {
		sl, sc := st.start_line, st.start_col
		reset_framer_value(st)
		return {status = .Ready, lo = lo, hi = len(buf), consume = len(buf), had_delim = true, start_line = sl, start_col = sc}
	}
	st.scan_pos = len(buf) - lo
	return {status = .Need_More, consume = lo, start_line = st.start_line, start_col = st.start_col}
}

@(private = "file")
next_json_values_batch :: proc "contextless" (buf: []u8, eof: bool, target: int, st: ^Record_Framer) -> Record_Frame {
	if len(buf) == 0 {
		if eof {
			reset_framer_value(st)
			return {status = .Eof, start_line = st.line, start_col = st.col}
		}
		return {status = .Need_More, start_line = st.line, start_col = st.col}
	}
	if eof {
		first_lo := 0
		if !st.active {
			ws := 0
			for ws < len(buf) {
				c := buf[ws]
				if c == ' ' || c == '\t' || c == '\r' {
					st.col += 1
					ws += 1
				} else if c == '\n' {
					st.line += 1
					st.col = 0
					ws += 1
				} else {
					break
				}
			}
			if ws == len(buf) {
				reset_framer_value(st)
				return {status = .Eof, consume = ws, start_line = st.line, start_col = st.col}
			}
			first_lo = ws
			st.start_line = st.line
			st.start_col = st.col
		}
		sl, sc := st.start_line, st.start_col
		reset_framer_value(st)
		return {status = .Ready, lo = first_lo, hi = len(buf), consume = len(buf), had_delim = true, start_line = sl, start_col = sc}
	}

	t := max(target, 1)
	win := min(len(buf), t)
	pos := clamp(st.scan_pos, 0, len(buf))
	last_val_end := 0
	last_line := st.line
	last_col := st.col
	lead_ws := 0

	for pos < len(buf) {
		if pos >= win && last_val_end > 0 {
			break
		}
		limit := win if last_val_end > 0 else len(buf)
		if !st.active {
			for pos < limit {
				c := buf[pos]
				if c == ' ' || c == '\t' || c == '\r' {
					st.col += 1
					pos += 1
				} else if c == '\n' {
					st.line += 1
					st.col = 0
					pos += 1
				} else {
					break
				}
			}
			if pos >= limit {
				break
			}
			if last_val_end == 0 {
				lead_ws = pos
				st.start_line = st.line
				st.start_col = st.col
			}
			first := buf[pos]
			switch first {
			case '{', '[':
				st.active = true
				st.val_kind = 1
				st.depth = 0
				st.in_str = false
				st.esc = false
			case '"':
				st.active = true
				st.val_kind = 2
				st.esc = false
				st.col += 1
				pos += 1
			case '}', ']', ':', ',':
				st.col += 1
				pos += 1
				last_val_end = pos
				last_line = st.line
				last_col = st.col
				continue
			case:
				st.active = true
				st.val_kind = 3
				st.col += 1
				pos += 1
			}
		}

		switch st.val_kind {
		case 1:
			for pos < limit {
				c := buf[pos]
				pos += 1
				if c == '\n' {
					st.line += 1
					st.col = 0
				} else {
					st.col += 1
				}
				if st.in_str {
					if st.esc {
						st.esc = false
					} else if c == '\\' {
						st.esc = true
					} else if c == '"' {
						st.in_str = false
					}
				} else {
					switch c {
					case '"':
						st.in_str = true
					case '{', '[':
						st.depth += 1
					case '}', ']':
						st.depth -= 1
						if st.depth == 0 {
							last_val_end = pos
							last_line = st.line
							last_col = st.col
							st.active = false
							st.val_kind = 0
						}
					}
				}
				if !st.active {
					break
				}
			}
		case 2:
			for pos < limit {
				c := buf[pos]
				pos += 1
				if c == '\n' {
					st.line += 1
					st.col = 0
				} else {
					st.col += 1
				}
				if st.esc {
					st.esc = false
				} else if c == '\\' {
					st.esc = true
				} else if c == '"' {
					last_val_end = pos
					last_line = st.line
					last_col = st.col
					st.active = false
					st.val_kind = 0
					break
				}
			}
		case 3:
			for pos < limit {
				c := buf[pos]
				if is_json_delim(c) {
					last_val_end = pos
					last_line = st.line
					last_col = st.col
					st.active = false
					st.val_kind = 0
					break
				}
				st.col += 1
				pos += 1
			}
		}
		if st.active {
			break
		}
	}

	if last_val_end > 0 {
		sl, sc := st.start_line, st.start_col
		st.line = last_line
		st.col = last_col
		reset_framer_value(st)
		return {status = .Ready, lo = lead_ws, hi = last_val_end, consume = last_val_end, had_delim = true, start_line = sl, start_col = sc}
	}
	if !st.active {
		st.scan_pos = 0
		return {status = .Need_More, consume = len(buf), start_line = st.line, start_col = st.col}
	}
	st.scan_pos = len(buf) - lead_ws
	return {status = .Need_More, consume = lead_ws, start_line = st.start_line, start_col = st.start_col}
}

@(private = "file")
next_dsv_span :: proc "contextless" (buf: []u8, eof: bool, spec: Spec, opts: Frame_Options, st: ^Record_Framer) -> Record_Frame {
	if len(buf) == 0 {
		return {status = .Eof if eof else .Need_More, start_line = st.line, start_col = 0}
	}
	if !dsv_is_csv(spec) {
		from := clamp(st.scan_pos, 0, len(buf))
		if rel := kernel.index_byte(buf[from:], '\n'); rel >= 0 {
			end := from + rel + 1
			sl := st.line
			st.line += 1
			st.col = 0
			reset_framer_value(st)
			return {status = .Ready, lo = 0, hi = end, consume = end, had_delim = true, start_line = sl, start_col = 0}
		}
		if eof {
			sl := st.line
			reset_framer_value(st)
			return {status = .Ready, lo = 0, hi = len(buf), consume = len(buf), had_delim = true, start_line = sl, start_col = 0}
		}
		st.scan_pos = len(buf)
		return {status = .Need_More, start_line = st.line, start_col = 0}
	}

	if !st.active {
		st.active = true
		st.start_line = st.line
		st.start_col = 0
		st.in_str = false
		st.esc = false
		st.at_start = true
		st.is_comment = opts.comment != 0 && buf[0] == opts.comment
		st.scan_pos = 0
	}
	pos := clamp(st.scan_pos, 0, len(buf))
	if st.is_comment {
		if rel := kernel.index_byte(buf[pos:], '\n'); rel >= 0 {
			end := pos + rel + 1
			sl := st.start_line
			st.line += 1
			st.col = 0
			reset_framer_value(st)
			return {status = .Ready, lo = 0, hi = end, consume = end, had_delim = true, start_line = sl, start_col = 0}
		}
		if eof {
			sl := st.start_line
			reset_framer_value(st)
			return {status = .Ready, lo = 0, hi = len(buf), consume = len(buf), had_delim = true, start_line = sl, start_col = 0}
		}
		st.scan_pos = len(buf)
		return {status = .Need_More, start_line = st.start_line, start_col = 0}
	}

	delim := dsv_effective_delim(spec, opts)
	_ = opts.lazy_quotes // RFC 4180 quotes only open at field start (`at_start`), which handles both strict and `.Bare_Quote`.
	for pos < len(buf) {
		c := buf[pos]
		pos += 1
		if st.in_str {
			if st.esc {
				if c == '"' {
					st.esc = false
					continue
				}
				st.in_str = false
				st.esc = false
			} else {
				if c == '"' {
					st.esc = true
				} else if c == '\n' {
					st.line += 1
				}
				continue
			}
		}
		if c == '\n' {
			sl := st.start_line
			st.line += 1
			st.col = 0
			reset_framer_value(st)
			return {status = .Ready, lo = 0, hi = pos, consume = pos, had_delim = true, start_line = sl, start_col = 0}
		}
		if c == '"' && st.at_start {
			st.in_str = true
			st.at_start = false
		} else {
			st.at_start = c == delim
		}
	}

	if eof {
		sl := st.start_line
		reset_framer_value(st)
		return {status = .Ready, lo = 0, hi = len(buf), consume = len(buf), had_delim = true, start_line = sl, start_col = 0}
	}
	st.scan_pos = len(buf)
	return {status = .Need_More, start_line = st.start_line, start_col = 0}
}

@(private = "file")
next_csv_batch :: proc "contextless" (buf: []u8, eof: bool, target: int, spec: Spec, opts: Frame_Options, st: ^Record_Framer) -> Record_Frame {
	if len(buf) == 0 {
		return {status = .Eof if eof else .Need_More}
	}
	if eof {
		reset_framer_value(st)
		return {status = .Ready, lo = 0, hi = len(buf), consume = len(buf), had_delim = true}
	}

	t := max(target, 1)
	win := min(len(buf), t)
	delim := dsv_effective_delim(spec, opts)
	comment := opts.comment
	if !st.active {
		st.active = true
		st.in_str = false
		st.esc = false
		st.at_start = true
		st.is_comment = comment != 0 && buf[0] == comment
		st.scan_pos = 0
	}

	pos := clamp(st.scan_pos, 0, len(buf))
	last_row_end := 0
	last_line := st.line

	for pos < len(buf) {
		if pos >= win && last_row_end > 0 {
			break
		}
		if st.is_comment {
			limit := win if last_row_end > 0 else len(buf)
			if rel := kernel.index_byte(buf[pos:limit], '\n'); rel >= 0 {
				pos += rel + 1
				st.line += 1
				last_row_end = pos
				last_line = st.line
				st.is_comment = pos < len(buf) && comment != 0 && buf[pos] == comment
				st.in_str = false
				st.esc = false
				st.at_start = true
				continue
			}
			pos = limit
			break
		}

		c := buf[pos]
		pos += 1
		if st.in_str {
			if st.esc {
				if c == '"' {
					st.esc = false
					continue
				}
				st.in_str = false
				st.esc = false
			} else {
				if c == '"' {
					st.esc = true
				} else if c == '\n' {
					st.line += 1
				}
				continue
			}
		}
		if c == '\n' {
			st.line += 1
			last_row_end = pos
			last_line = st.line
			st.at_start = true
			st.is_comment = pos < len(buf) && comment != 0 && buf[pos] == comment
			continue
		}
		if c == '"' && st.at_start {
			st.in_str = true
			st.at_start = false
		} else {
			st.at_start = c == delim
		}
	}

	if last_row_end > 0 {
		st.line = last_line
		st.col = 0
		reset_framer_value(st)
		return {status = .Ready, lo = 0, hi = last_row_end, consume = last_row_end, had_delim = true}
	}
	st.scan_pos = len(buf)
	return {status = .Need_More}
}
