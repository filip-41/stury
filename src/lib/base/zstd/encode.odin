package zstd

import "core:io"

// Pure-Odin RFC 8878 Zstandard encoder: one-shot `compress` and bounded-memory streaming
// `Stream_Writer`, supporting levels 1..9, optional XXH64 content checksum, and optional
// formatted/raw `Dictionary`. LZ77 match finding and window management live in `encode_lz77.odin`.

@(private = "file")
ENC_DEFAULT_WINDOW_LOG :: u8(18) // 256 KiB
@(private = "file")
ENC_MIN_WINDOW_LOG :: u8(10) // 1 KiB
@(private = "file")
ENC_MAX_WINDOW_LOG :: u8(22) // 4 MiB

Compress_Options :: struct {
	level:      int,         // 0 = default (3), clamped to 1..=9
	checksum:   bool,        // emit 32-bit XXH64 content checksum at end of frame
	dict:       ^Dictionary, // optional formatted or raw dictionary
	window_log: u8,          // 0 = default (18 = 256 KiB), clamped to 10..=22
}

@(private)
effective_window_log :: proc "contextless" (wlog: u8) -> u8 {
	w := wlog if wlog != 0 else ENC_DEFAULT_WINDOW_LOG
	return clamp(w, ENC_MIN_WINDOW_LOG, ENC_MAX_WINDOW_LOG)
}

// Chooses table mode (0 = Predefined, 1 = RLE, 2 = FSE_Compressed) for one sequence stream.
// Precondition: `max_sym_limit < len(counts)` and `max_sym_limit < len(out_probs)`.
@(private = "file")
choose_seq_table :: proc(
	counts: []u32,
	total: u32,
	max_sym_limit: int,
	max_log: u8,
	predef: ^FSE_Enc_Table,
	out_tbl: ^FSE_Enc_Table,
	out_probs: []i16,
) -> (mode: u8, rle_sym: u8, fse_max_sym: int, fse_log: u8) #no_bounds_check {
	// Ensures `of_to_code` stays within `PREDEF_OF_ENC.max_sym` (28) whenever predefined fallback is used.
	#assert(ENC_MAX_WINDOW_LOG <= 28)

	n_present := 0
	only_sym := u8(0)
	max_sym := 0
	for s in 0 ..= max_sym_limit {
		if counts[s] > 0 {
			n_present += 1
			only_sym = u8(s)
			max_sym = s
		}
	}
	if n_present == 1 {
		fse_build_rle_enc_table(out_tbl, only_sym)
		return 1, only_sym, 0, 0
	}

	// Predefined tables cover every symbol in `0..=predef.max_sym`.
	can_predef := max_sym <= int(predef.max_sym)

	// Build a normalized FSE table when sequence count justifies header overhead or predefined lacks a symbol.
	if total >= 128 || !can_predef {
		tlog, ok := fse_normalize_counts(out_probs, counts, total, max_sym, max_log)
		if ok && fse_build_enc_table(out_tbl, out_probs[:max_sym + 1], tlog) {
			return 2, 0, max_sym, tlog
		}
	}

	out_tbl^ = predef^
	return 0, 0, 0, 0
}

// Encodes `es.seqs` into `dst` (RFC 8878 §3.1.1.3.2).
// Precondition: every sequence has `ll <= MAX_BLOCK_SIZE`, `3 <= ml <= MAX_BLOCK_SIZE + 3`, and `of_val >= 1`.
@(private = "file")
encode_sequences_section :: proc(es: ^Encoder_State, dst: ^[dynamic]u8) -> bool #no_bounds_check {
	n := len(es.seqs)
	if n == 0 {
		return append_byte(dst, u8(0))
	}

	// Write Number_of_Sequences (RFC 8878 §3.1.1.3.2).
	if n < 128 {
		if !append_byte(dst, u8(n)) { return false }
	} else if n < 0x7F00 {
		b := [2]u8{u8((n >> 8) + 128), u8(n & 0xFF)}
		if !append_bytes(dst, b[:]) { return false }
	} else {
		v := n - 0x7F00
		b := [3]u8{u8(255), u8(v & 0xFF), u8((v >> 8) & 0xFF)}
		if !append_bytes(dst, b[:]) { return false }
	}

	ll_counts: [36]u32
	of_counts: [32]u32
	ml_counts: [53]u32
	for seq in es.seqs {
		llc, _, _ := ll_to_code(seq.ll)
		ofc, _, _ := of_to_code(seq.of_val)
		mlc, _, _ := ml_to_code(seq.ml)
		ll_counts[llc] += 1
		of_counts[ofc] += 1
		ml_counts[mlc] += 1
	}

	ll_tbl, of_tbl, ml_tbl: FSE_Enc_Table
	ll_probs: [36]i16
	of_probs: [32]i16
	ml_probs: [53]i16

	ll_mode, ll_rle, ll_max, ll_log := choose_seq_table(ll_counts[:], u32(n), 35, 9, &PREDEF_LL_ENC, &ll_tbl, ll_probs[:])
	of_mode, of_rle, of_max, of_log := choose_seq_table(of_counts[:], u32(n), 31, 8, &PREDEF_OF_ENC, &of_tbl, of_probs[:])
	ml_mode, ml_rle, ml_max, ml_log := choose_seq_table(ml_counts[:], u32(n), 52, 9, &PREDEF_ML_ENC, &ml_tbl, ml_probs[:])

	modes := (ll_mode << 6) | (of_mode << 4) | (ml_mode << 2)
	if !append_byte(dst, modes) {
		return false
	}

	// Write table headers in decoder read order: LL, OF, ML.
	switch ll_mode {
	case 1: if !append_byte(dst, ll_rle) { return false }
	case 2: if !fse_write_header(dst, ll_probs[:ll_max + 1], ll_log) { return false }
	}
	switch of_mode {
	case 1: if !append_byte(dst, of_rle) { return false }
	case 2: if !fse_write_header(dst, of_probs[:of_max + 1], of_log) { return false }
	}
	switch ml_mode {
	case 1: if !append_byte(dst, ml_rle) { return false }
	case 2: if !fse_write_header(dst, ml_probs[:ml_max + 1], ml_log) { return false }
	}

	// Encode sequences bitstream in exact reverse of decoder read order.
	bw := bit_writer_init(dst)
	last := es.seqs[n - 1]
	llc, llex, llb := ll_to_code(last.ll)
	ofc, ofex, ofb := of_to_code(last.of_val)
	mlc, mlex, mlb := ml_to_code(last.ml)

	ll_state := fse_init_state(&ll_tbl, llc)
	of_state := fse_init_state(&of_tbl, ofc)
	ml_state := fse_init_state(&ml_tbl, mlc)

	// Last sequence extra bits: LL, ML, OF (reverse of decoder's OF, ML, LL).
	bit_writer_add(&bw, u64(llex), uint(llb))
	bit_writer_add(&bw, u64(mlex), uint(mlb))
	bit_writer_add(&bw, u64(ofex), uint(ofb))

	for i := n - 2; i >= 0; i -= 1 {
		seq := es.seqs[i]
		llc, llex, llb = ll_to_code(seq.ll)
		ofc, ofex, ofb = of_to_code(seq.of_val)
		mlc, mlex, mlb = ml_to_code(seq.ml)

		// State update bits in reverse of decoder's LL, ML, OF -> write OF, ML, LL.
		fse_encode_symbol(&bw, &of_tbl, &of_state, ofc)
		fse_encode_symbol(&bw, &ml_tbl, &ml_state, mlc)
		fse_encode_symbol(&bw, &ll_tbl, &ll_state, llc)

		// Extra bits in reverse of decoder's OF, ML, LL -> write LL, ML, OF.
		bit_writer_add(&bw, u64(llex), uint(llb))
		bit_writer_add(&bw, u64(mlex), uint(mlb))
		bit_writer_add(&bw, u64(ofex), uint(ofb))
	}

	// Initial states in reverse of decoder's LL, OF, ML -> write ML, OF, LL.
	fse_flush_state(&bw, &ml_tbl, ml_state)
	fse_flush_state(&bw, &of_tbl, of_state)
	fse_flush_state(&bw, &ll_tbl, ll_state)

	return bit_writer_close(&bw)
}

@(private = "file")
append_block_header :: proc(dst: ^[dynamic]u8, last_block: bool, block_type: u32, block_size: int) -> bool {
	bh := (u32(1) if last_block else u32(0)) | (block_type << 1) | (u32(block_size) << 3)
	b := [3]u8{u8(bh), u8(bh >> 8), u8(bh >> 16)}
	return append_bytes(dst, b[:])
}

// Encodes `block_len` bytes currently appended at `es.win_buf[es.hist_len : es.hist_len + block_len]`,
// writing the complete block (3-byte header + payload) into `dst`, then slides `win_buf` unless `last_block`.
// Precondition: `es.hist_len + block_len == len(es.win_buf)` and `block_len <= MAX_BLOCK_SIZE`.
@(private = "file")
encode_current_block :: proc(es: ^Encoder_State, dst: ^[dynamic]u8, block_len: int, last_block: bool) -> Error #no_bounds_check {
	block_start := es.hist_len
	block := es.win_buf[block_start : block_start + block_len]

	// Empty block (e.g. 0-byte input frame).
	if block_len == 0 {
		if !append_block_header(dst, last_block, 0, 0) {
			return .Out_Of_Memory
		}
		return .None
	}

	// RLE block fast path (all bytes equal).
	b0 := block[0]
	all_same := true
	for b in block[1:] {
		if b != b0 {
			all_same = false
			break
		}
	}
	if all_same && block_len >= 4 {
		if !append_block_header(dst, last_block, 1, block_len) {
			return .Out_Of_Memory
		}
		if !append_byte(dst, b0) {
			return .Out_Of_Memory
		}
		if !last_block {
			// Index the tail so matches in the next block use small offsets (1..256).
			tail := min(block_len, 256)
			index_range(es, block_start + block_len - tail, block_start + block_len)
			slide_window(es, block_len)
		}
		return .None
	}

	// Save state so Raw fallback leaves decoder-synchronized state untouched.
	saved_rep := es.rep
	saved_huf := es.prev_huf

	if !lz77_parse_block(es, block_start, block_len) {
		return .Out_Of_Memory
	}

	clear(&es.block_buf)
	ok := encode_literals_section(&es.block_buf, es.literals[:], &es.prev_huf, &es.huf_buf, &es.scratch)
	if ok {
		ok = encode_sequences_section(es, &es.block_buf)
	}

	if ok && len(es.block_buf) > 0 && len(es.block_buf) < block_len {
		if !append_block_header(dst, last_block, 2, len(es.block_buf)) {
			return .Out_Of_Memory
		}
		if !append_bytes(dst, es.block_buf[:]) {
			return .Out_Of_Memory
		}
	} else {
		// Incompressible block -> Raw block fallback, restoring persistent state.
		es.rep = saved_rep
		es.prev_huf = saved_huf
		if !append_block_header(dst, last_block, 0, block_len) {
			return .Out_Of_Memory
		}
		if !append_bytes(dst, block) {
			return .Out_Of_Memory
		}
	}

	if !last_block {
		slide_window(es, block_len)
	}
	return .None
}

@(private = "file")
write_frame_header :: proc(
	dst: ^[dynamic]u8,
	single_segment: bool,
	has_fcs: bool,
	fcs: u64,
	window_log: u8,
	checksum: bool,
	dict_id: u32,
) -> bool {
	if !append_u32le(dst, MAGIC) {
		return false
	}

	fcs_flag: u8 = 0
	if has_fcs {
		if fcs < 256 && single_segment {
			fcs_flag = 0
		} else if fcs >= 256 && fcs < 65536 + 256 {
			fcs_flag = 1
		} else if fcs <= u64(max(u32)) {
			fcs_flag = 2
		} else {
			fcs_flag = 3
		}
	}

	dict_flag: u8 = 0
	if dict_id != 0 {
		if dict_id <= 0xFF {
			dict_flag = 1
		} else if dict_id <= 0xFFFF {
			dict_flag = 2
		} else {
			dict_flag = 3
		}
	}

	fhd := (fcs_flag << 6) | (u8(0x20) if single_segment else 0) | (u8(0x04) if checksum else 0) | dict_flag
	if !append_byte(dst, fhd) {
		return false
	}

	if !single_segment {
		wd := (window_log - 10) << 3
		if !append_byte(dst, wd) {
			return false
		}
	}

	switch dict_flag {
	case 1:
		if !append_byte(dst, u8(dict_id)) { return false }
	case 2:
		if !append_u16le(dst, u16(dict_id)) { return false }
	case 3:
		if !append_u32le(dst, dict_id) { return false }
	}

	if has_fcs {
		switch fcs_flag {
		case 0:
			if !append_byte(dst, u8(fcs)) { return false }
		case 1:
			if !append_u16le(dst, u16(fcs - 256)) { return false }
		case 2:
			if !append_u32le(dst, u32(fcs)) { return false }
		case 3:
			if !append_u64le(dst, fcs) { return false }
		}
	}
	return true
}

// Compresses `src` into a newly allocated Zstandard frame slice.
// Caller frees `out` with `delete(out, allocator)`.
@(require_results)
compress :: proc(src: []u8, opts := Compress_Options{}, allocator := context.allocator) -> (out: []u8, err: Error) {
	buf := make([dynamic]u8, allocator)
	err = compress_into(&buf, src, opts, allocator)
	if err != .None {
		delete(buf)
		return nil, err
	}
	shrink(&buf)
	return buf[:], .None
}

// Compresses `src` into a Zstandard frame, appending to `dst`.
// On error, `dst` is truncated back to its initial length.
@(private, require_results)
compress_into :: proc(dst: ^[dynamic]u8, src: []u8, opts := Compress_Options{}, scratch_allocator := context.allocator) -> (err: Error) {
	init_len := len(dst^)
	defer if err != .None {
		resize(dst, init_len)
	}

	wlog := effective_window_log(opts.window_log)
	// RFC 8878 §3.1.1.1.2: only set Single_Segment when input fits within the encoder's declared window.
	single_seg := u64(len(src)) <= (u64(1) << wlog)
	dict_id := opts.dict.dict_id if opts.dict != nil else u32(0)

	if !write_frame_header(dst, single_seg, true, u64(len(src)), wlog, opts.checksum, dict_id) {
		return .Out_Of_Memory
	}

	// Inputs < 4 bytes cannot form RLE or LZ77 matches; emit a single Raw block without allocating `Encoder_State`.
	if len(src) < 4 {
		if !append_block_header(dst, true, 0, len(src)) {
			return .Out_Of_Memory
		}
		if len(src) > 0 && !append_bytes(dst, src) {
			return .Out_Of_Memory
		}
		if opts.checksum {
			if !append_u32le(dst, xxh64_checksum32(src)) {
				return .Out_Of_Memory
			}
		}
		return .None
	}

	es, eerr := encoder_state_init(opts, single_seg, scratch_allocator)
	if eerr != .None {
		return eerr
	}
	defer encoder_state_destroy(es)

	// RFC 8878 §3.1.1.2.3: Block_Maximum_Size = min(Window_Size, 128 KB).
	max_block := min(MAX_BLOCK_SIZE, es.window_size)
	pos := 0
	for pos < len(src) {
		chunk_len := min(len(src) - pos, max_block)
		last := (pos + chunk_len) == len(src)
		if !append_bytes(&es.win_buf, src[pos : pos + chunk_len]) {
			return .Out_Of_Memory
		}
		if berr := encode_current_block(es, dst, chunk_len, last); berr != .None {
			return berr
		}
		pos += chunk_len
	}

	if opts.checksum {
		if !append_u32le(dst, xxh64_checksum32(src)) {
			return .Out_Of_Memory
		}
	}
	return .None
}

// Bounded-memory streaming Zstandard frame writer.
Stream_Writer :: struct {
	w:           io.Writer,
	es:          ^Encoder_State,
	out_buf:     [dynamic]u8,
	pending:     int,
	xxh:         XXH64_State,
	dict_id:     u32,
	window_log:  u8,
	checksum:    bool,
	header_sent: bool,
	closed:      bool,
	err:         Error,
	io_err:      io.Error,
}

@(require_results)
stream_writer_init :: proc(
	sw: ^Stream_Writer,
	w: io.Writer,
	opts := Compress_Options{},
	allocator := context.allocator,
) -> Error {
	sw^ = {}
	wlog := effective_window_log(opts.window_log)

	es, eerr := encoder_state_init(opts, false, allocator)
	if eerr != .None {
		return eerr
	}
	sw.w = w
	sw.es = es
	sw.out_buf.allocator = allocator
	sw.checksum = opts.checksum
	sw.dict_id = opts.dict.dict_id if opts.dict != nil else u32(0)
	sw.window_log = wlog
	if opts.checksum {
		xxh64_init(&sw.xxh)
	}
	return .None
}

stream_writer_destroy :: proc(sw: ^Stream_Writer) {
	if sw == nil {
		return
	}
	encoder_state_destroy(sw.es)
	sw.es = nil
	delete(sw.out_buf)
	sw.out_buf = {}
}

@(private = "file")
sw_io_error :: proc "contextless" (sw: ^Stream_Writer) -> io.Error {
	return sw.io_err if sw.io_err != nil else .Short_Write
}

@(private = "file")
sw_write_all :: proc(sw: ^Stream_Writer, data: []u8) -> Error {
	rem := data
	for len(rem) > 0 {
		n, werr := io.write(sw.w, rem)
		if werr != nil {
			sw.io_err = werr
			sw.err = .Io_Error
			return .Io_Error
		}
		if n <= 0 || n > len(rem) {
			sw.io_err = .Short_Write
			sw.err = .Io_Error
			return .Io_Error
		}
		rem = rem[n:]
	}
	return .None
}

@(private = "file")
sw_flush_block :: proc(sw: ^Stream_Writer, last_block: bool) -> Error {
	clear(&sw.out_buf)
	if !sw.header_sent {
		if !write_frame_header(&sw.out_buf, false, false, 0, sw.window_log, sw.checksum, sw.dict_id) {
			sw.err = .Out_Of_Memory
			return .Out_Of_Memory
		}
		sw.header_sent = true
	}
	if berr := encode_current_block(sw.es, &sw.out_buf, sw.pending, last_block); berr != .None {
		sw.err = berr
		return berr
	}
	sw.pending = 0
	if last_block && sw.checksum {
		if !append_u32le(&sw.out_buf, xxh64_digest32(&sw.xxh)) {
			sw.err = .Out_Of_Memory
			return .Out_Of_Memory
		}
	}
	return sw_write_all(sw, sw.out_buf[:])
}

@(require_results)
stream_writer_write :: proc(sw: ^Stream_Writer, data: []u8) -> (written: int, err: io.Error) {
	if sw == nil || sw.es == nil || sw.closed {
		return 0, .Closed
	}
	if sw.err != .None {
		return 0, sw_io_error(sw)
	}
	if len(data) == 0 {
		return 0, nil
	}
	if sw.checksum {
		xxh64_update(&sw.xxh, data)
	}

	// RFC 8878 §3.1.1.2.3: Block_Maximum_Size = min(Window_Size, 128 KB).
	max_block := min(MAX_BLOCK_SIZE, sw.es.window_size)
	rem := data
	for len(rem) > 0 {
		// Flush full blocks lazily when more bytes arrive so the final block carries Last_Block=1.
		// Keeping non-final blocks equal to `max_block` (which divides power-of-two `window_size`)
		// also guarantees dictionary bytes in `win_buf` shift out right at `frame_written == window_size` (RFC 8878 §3.1.1.5).
		if sw.pending == max_block {
			if ferr := sw_flush_block(sw, false); ferr != .None {
				return written, sw_io_error(sw)
			}
		}
		take := min(len(rem), max_block - sw.pending)
		if !append_bytes(&sw.es.win_buf, rem[:take]) {
			sw.err = .Out_Of_Memory
			return written, .Short_Write
		}
		sw.pending += take
		rem = rem[take:]
		written += take
	}
	return written, nil
}

// Finishes the Zstandard frame (emitting the final block and optional XXH64 checksum).
@(require_results)
stream_writer_close :: proc(sw: ^Stream_Writer) -> Error {
	if sw == nil || sw.es == nil {
		return .None
	}
	if sw.closed {
		return sw.err
	}
	sw.closed = true
	if sw.err != .None {
		return sw.err
	}
	return sw_flush_block(sw, true)
}
