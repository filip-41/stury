// Fast 64-byte SIMD and scalar statement, line, and PostgreSQL COPY data skipping.
#+vet !unused-imports
package ddl

import "base:intrinsics"
import "stury:lib/base/kernel"

// The bytes that can hide a `;` from a statement's end, or end it: quotes, comment starts, parentheses, `[` and `;`.
@(private)
STATEMENT_BYTES :: [4]u64{
	1 << '"' | 1 << '$' | 1 << '\'' | 1 << '(' | 1 << ')' | 1 << '-' | 1 << '/' | 1 << ';',
	1 << ('[' - 64) | 1 << ('`' - 64),
	0,
	0,
}

// Nibble classes for 64-byte statement skipping (zero false positives across all 256 byte values):
// 0x01 = `'`, 0x02 = `(`, 0x04 = `)`, 0x08 = `\`, 0x70 = rare (`"`, `$`, `-`, `/`, `;`, `[`, `` ` ``).
@(private = "file") SKIP_SQ   :: u8(0x01)
@(private = "file") SKIP_LP   :: u8(0x02)
@(private = "file") SKIP_RP   :: u8(0x04)
@(private = "file") SKIP_BS   :: u8(0x08)
@(private = "file") SKIP_RARE :: u8(0x70)

@(private = "file", rodata)
SKIP_TABLE := kernel.Nibble_Table{
	lo = {0 = 0x40, 2 = 0x10, 4 = 0x10, 7 = 0x01, 8 = 0x02, 9 = 0x04, 11 = 0x20, 12 = 0x08, 13 = 0x10, 15 = 0x10},
	hi = {2 = 0x17, 3 = 0x20, 5 = 0x28, 6 = 0x40},
}

// Skips 64-byte blocks of a statement containing only normal bytes, `'...'` strings (no `\`), and `(` / `)`.
// Stops before any block with `\`, or any outside-quote `;`, comment start, `"`, `` ` ``, `[`, or `$`, rewinding
// to the opening `'` if a string is currently open so the scalar path handles escapes and errors identically.
@(private = "file", enable_target_feature = kernel.FEATURES[kernel.Tier(0)])
skip_statement_blocks :: #force_no_inline proc "contextless" (src: []u8, start_pos, start_depth: int) -> (pos, depth: int) {
	pos, depth = start_pos, start_depth
	when !kernel.NO_SIMD {
		p := raw_data(src)
		n := len(src)
		in_sq := u64(0)
		prev_was_sq := u64(0)
		sq_start := start_pos
		for pos + 64 <= n {
			cls := kernel.classes(kernel.Tier(0), kernel.load(p[pos:]), SKIP_TABLE)
			if kernel.any_lane(kernel.has(cls, SKIP_BS)) {
				break
			}
			sq := kernel.pack(kernel.has(cls, SKIP_SQ))
			span := kernel.prefix_xor(kernel.Tier(0), sq) ~ in_sq
			outside := ~span
			if kernel.pack(kernel.has(cls, SKIP_RARE)) & outside != 0 {
				break
			}
			open := kernel.pack(kernel.has(cls, SKIP_LP)) & outside
			close := kernel.pack(kernel.has(cls, SKIP_RP)) & outside
			if close == 0 {
				depth += int(intrinsics.count_ones(open))
			} else if open == 0 {
				depth = max(depth - int(intrinsics.count_ones(close)), 0)
			} else {
				for bits := open | close; bits != 0; bits &= bits - 1 {
					if open & (bits & -bits) != 0 {
						depth += 1
					} else {
						depth = max(depth - 1, 0)
					}
				}
			}
			if true_open := sq & span &~ ((sq << 1) | prev_was_sq); true_open != 0 {
				sq_start = pos + 63 - int(intrinsics.count_leading_zeros(true_open))
			}
			in_sq = u64(i64(span) >> 63)
			prev_was_sq = sq >> 63
			pos += 64
		}
		if in_sq != 0 || (prev_was_sq != 0 && pos < n && p[pos] == '\'') {
			pos = sq_start
		}
	}
	return
}

// Skips the bytes of a statement from `l.pos`, at parenthesis depth `depth`, past the `;` that ends it, reading only
// its strings, quoted names, comments and parentheses. A string or comment that does not end stops the skip at its
// start, where the next token reports it.
@(private)
lexer_skip_statement :: proc "contextless" (l: ^Lexer, depth: int) {
	depth := depth
	src := l.src
	n := len(src)
	// Delay the 64-byte SIMD loop until a statement exceeds 64 bytes so short statements (like `CREATE INDEX`) pay zero setup.
	next_bulk := l.pos + 64
	for l.pos < n {
		if l.pos >= next_bulk && n - l.pos >= 64 {
			before := l.pos
			l.pos, depth = skip_statement_blocks(src, l.pos, depth)
			if l.pos == before {
				next_bulk = before + 64
			}
		}
		i := kernel.index_set(src[l.pos:], l.statement)
		if i < 0 {
			l.pos = n
			return
		}
		pos := l.pos + i
		c := src[pos]
		l.pos = pos + 1
		switch c {
		case '\'':
			l.pos = pos
			esc: Quote_Escape
			if l.backslashes {
				esc = .MySQL
			} else if pos > 0 && src[pos - 1] | 0x20 == 'e' && (pos == 1 || !is_ident_cont(src[pos - 2])) {
				esc = .Pg
			}
			if scan_quoted(l, '\'', pos, .String, esc).kind == .Error {
				l.pos = pos - 1 if esc == .Pg else pos
				return
			}
		case '(':
			depth += 1
		case ')':
			depth = max(depth - 1, 0)
		case ';':
			if depth == 0 {
				return
			}
		case '"', '`':
			l.pos = pos
			l.backslashes ||= c == '`'
			if scan_quoted(l, c, pos, .Quoted_Ident, .None).kind == .Error {
				l.pos = pos
				return
			}
		case '[':
			if pos == 0 || !(is_ident_cont(src[pos - 1]) || src[pos - 1] == ']') {
				if pos + 1 < n && src[pos + 1] == ']' {
					l.pos = pos + 2
				} else {
					l.pos = pos
					if scan_quoted(l, ']', pos, .Quoted_Ident, .None).kind == .Error {
						l.pos = pos
						return
					}
				}
			}
		case '$':
			if pos == 0 || !is_ident_cont(src[pos - 1]) {
				if tok, ok := scan_dollar_quoted(l, pos); ok && tok.kind == .Error {
					l.pos = pos
					return
				}
			}
		case '-':
			if pos + 1 < n && src[pos + 1] == '-' {
				lexer_skip_line(l)
			}
		case '/':
			if pos + 1 < n && src[pos + 1] == '*' {
				l.pos = pos
				if skip_ws_and_comments(l) >= 0 {
					l.pos = pos
					return
				}
			}
		}
	}
}

// Skips to the start of the next line.
@(private)
lexer_skip_line :: proc "contextless" (l: ^Lexer) {
	if i := kernel.index_byte(l.src[l.pos:], '\n'); i >= 0 {
		l.pos += i + 1
	} else {
		l.pos = len(l.src)
	}
}

// Skips the rest of the line of a `COPY ... FROM stdin;` and its rows, up to and past the line of `\.` that ends them.
@(private)
lexer_skip_copy_rows :: proc "contextless" (l: ^Lexer) {
	lexer_skip_line(l)
	for l.pos < len(l.src) {
		end := l.pos + 2 <= len(l.src) && l.src[l.pos] == '\\' && l.src[l.pos + 1] == '.' &&
			(l.pos + 2 == len(l.src) || l.src[l.pos + 2] == '\n' || l.src[l.pos + 2] == '\r')
		lexer_skip_line(l)
		if end {
			return
		}
	}
}
