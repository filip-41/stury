package config_test

import "core:strings"
import "core:testing"
import "stury:lib/codec/config"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:testkit"

@(test)
config_utf8_and_comment_scan :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ok_src := transmute([]u8)string("hello world café 日本語\nnext")
	end, bad_at, trunc, ok := config.scan_comment_line(ok_src, 0, false)
	testing.expect(t, ok && !trunc && bad_at == 0)
	testing.expect_value(t, string(ok_src[:end]), "hello world café 日本語")

	bad_src := []u8{'a', 'b', 0xFF, 'c', '\n'}
	_, bad2, trunc2, ok2 := config.scan_comment_line(bad_src, 0, false)
	testing.expect(t, !ok2 && !trunc2 && bad2 == 2)

	end3, _, _, ok3 := config.scan_comment_line(bad_src, 0, true)
	testing.expect(t, ok3 && end3 == 4)
}

@(test)
config_escape_decode_dotenv :: proc(t: ^testing.T) {
	testkit.deadline(t)
	buf: [256]u8
	s, ok := config.decode_quoted_into(transmute([]u8)string(`hi\n\t\$\u00e9\uD83D\uDE00\q`), buf[:], .Dotenv)
	testing.expect(t, ok)
	testing.expect_value(t, s, "hi\n\t$\u00e9\U0001F600q")

	// Non-ASCII literal after backslash decodes its full UTF-8 sequence.
	s2, ok2 := config.decode_quoted_into(transmute([]u8)string(`a\éb`), buf[:], .Dotenv)
	testing.expect(t, ok2)
	testing.expect_value(t, s2, "aéb")

	// INI escapes: `\xHH`, `\UHHHHHHHH`, `\;`, `\#`, `\0`.
	si, oki := config.decode_quoted_into(transmute([]u8)string(`hi\n\x41\U0001F600\;\#`), buf[:], .Ini)
	testing.expect(t, oki)
	testing.expect_value(t, si, "hi\nA\U0001F600;#")

	// HCL template escapes (`$${`, `%%{`) and nested `${...}` passthrough.
	sh, okh := config.decode_quoted_into(transmute([]u8)string(`$${a} ${"a ${"b"}"} %%{b}`), buf[:], .Hcl)
	testing.expect(t, okh)
	testing.expect_value(t, sh, `${a} ${"a ${"b"}"} %{b}`)

	// Tab-indented `<<-EOF` heredoc inside `${...}` template closes cleanly.
	hd_tpl := transmute([]u8)string("${<<-EOF\n  hi\n\tEOF\n}$${y}")
	end_tpl, ok_tpl := config.skip_hcl_template_span(hd_tpl, 0)
	testing.expect(t, ok_tpl)
	testing.expect_value(t, string(hd_tpl[end_tpl:]), "$${y}")
}

@(test)
config_write_double_quoted_and_long_stream_keys :: proc(t: ^testing.T) {
	testkit.deadline(t)
	out: write.Out
	testing.expect_value(t, write.out_start(&out, context.allocator, {}, 64), nil)
	config.write_double_quoted(&out, "a\"b\nc\b\f\x7f\x01é", true)
	bytes, err := write.out_finish(&out)
	defer delete(bytes)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, string(bytes), `"a\"b\nc\b\f\u007f\u0001\u00e9"`)

	// >512 B escaped token must compare equal and hash identically to its plain decoded form.
	sb_raw := strings.builder_make()
	defer strings.builder_destroy(&sb_raw)
	sb_dec := strings.builder_make()
	defer strings.builder_destroy(&sb_dec)
	for _ in 0 ..< 100 {
		strings.write_string(&sb_raw, `abcdef\n`)
		strings.write_string(&sb_dec, "abcdef\n")
	}
	raw_b := transmute([]u8)strings.to_string(sb_raw)
	dec_b := transmute([]u8)strings.to_string(sb_dec)
	tok_raw := tape.Token{kind = .String, lo = 0, n = u32(len(raw_b)), spelling = tape.SPELLING_DECODE}
	tok_dec := tape.Token{kind = .String, lo = 0, n = u32(len(dec_b)), spelling = 0}
	testing.expect(t, config.stream_quoted_same_text(raw_b, tok_raw, dec_b, tok_dec, .Dotenv))
	testing.expect_value(t, config.stream_quoted_key_hash(raw_b, tok_raw, .Dotenv), config.stream_quoted_key_hash(dec_b, tok_dec, .Dotenv))

	// Unescaped token (`SPELLING_DECODE == 0`) with literal `\n` must NOT be unescaped.
	lit_bs := transmute([]u8)string(`a\nb`)
	esc_bs := transmute([]u8)string(`a\\nb`)
	tok_lit := tape.Token{kind = .String, lo = 0, n = u32(len(lit_bs)), spelling = 0}
	tok_esc := tape.Token{kind = .String, lo = 0, n = u32(len(esc_bs)), spelling = tape.SPELLING_DECODE}
	testing.expect(t, config.stream_quoted_same_text(esc_bs, tok_esc, lit_bs, tok_lit, .Dotenv))
	testing.expect_value(t, config.stream_quoted_key_hash(esc_bs, tok_esc, .Dotenv), config.stream_quoted_key_hash(lit_bs, tok_lit, .Dotenv))

	lit_lf := transmute([]u8)string("a\nb")
	tok_lf := tape.Token{kind = .String, lo = 0, n = u32(len(lit_lf)), spelling = 0}
	testing.expect(t, !config.stream_quoted_same_text(lit_bs, tok_lit, lit_lf, tok_lf, .Dotenv))

	// HCL template escaping in `write_double_quoted`.
	out_hcl: write.Out
	testing.expect_value(t, write.out_start(&out_hcl, context.allocator, {}, 64), nil)
	config.write_double_quoted(&out_hcl, "a\"b\nc\b\f\x7f${x}%{y}", false, true)
	bytes_hcl, err_hcl := write.out_finish(&out_hcl)
	defer delete(bytes_hcl)
	testing.expect_value(t, err_hcl, nil)
	testing.expect_value(t, string(bytes_hcl), `"a\"b\nc\u0008\u000c\u007f$${x}%%{y}"`)
}
