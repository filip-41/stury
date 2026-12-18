package query

import "core:crypto/legacy/md5"
import "core:crypto/legacy/sha1"
import "core:crypto/sha2"
import hashing "core:hash"

// Pure-Odin digests (SHA-1, SHA-256, SHA-512, MD5, RFC 2104 HMAC, IEEE CRC-32) as lowercase hex.
// Uses leaf `core:crypto/*` packages directly rather than `core:crypto/hash` so linking query brings in no
// `core:os` or WASI `fd_*` imports and stays `freestanding_wasm32` clean.

Digest :: enum u8 {
	Sha1,
	Sha256,
	Sha512,
	Md5,
}

@(private = "file")
MOST_DIGEST :: 64

// The digest of the bytes of `s` by `kind`, as hex.
@(require_results)
digest_hex :: proc(h: ^Heap, s: string, kind: Digest) -> (res: Value, status: Status) {
	data := transmute([]u8)s
	buf: [MOST_DIGEST]u8
	n: int
	switch kind {
	case .Sha1:
		ctx: sha1.Context
		sha1.init(&ctx)
		sha1.update(&ctx, data)
		sha1.final(&ctx, buf[:sha1.DIGEST_SIZE])
		n = sha1.DIGEST_SIZE
	case .Sha256:
		ctx: sha2.Context_256
		sha2.init_256(&ctx)
		sha2.update(&ctx, data)
		sha2.final(&ctx, buf[:sha2.DIGEST_SIZE_256])
		n = sha2.DIGEST_SIZE_256
	case .Sha512:
		ctx: sha2.Context_512
		sha2.init_512(&ctx)
		sha2.update(&ctx, data)
		sha2.final(&ctx, buf[:sha2.DIGEST_SIZE_512])
		n = sha2.DIGEST_SIZE_512
	case .Md5:
		ctx: md5.Context
		md5.init(&ctx)
		md5.update(&ctx, data)
		md5.final(&ctx, buf[:md5.DIGEST_SIZE])
		n = md5.DIGEST_SIZE
	}
	return encode_hex(h, string(buf[:n]))
}

// The HMAC (RFC 2104) of the bytes of `s` under the bytes of `key` by `kind`, which is `.Sha256` or `.Sha512`, as hex.
@(require_results)
hmac_hex :: proc(h: ^Heap, s, key: string, kind: Digest) -> (res: Value, status: Status) {
	msg, kb := transmute([]u8)s, transmute([]u8)key
	buf: [MOST_DIGEST]u8
	n: int
	#partial switch kind {
	case .Sha256:
		n = hmac_sha2(sha2.Context_256, sha2.BLOCK_SIZE_256, sha2.DIGEST_SIZE_256, sha2.init_256, msg, kb, buf[:sha2.DIGEST_SIZE_256])
	case .Sha512:
		n = hmac_sha2(sha2.Context_512, sha2.BLOCK_SIZE_512, sha2.DIGEST_SIZE_512, sha2.init_512, msg, kb, buf[:sha2.DIGEST_SIZE_512])
	case:
		return {}, fail(h, .Types, .Encode, detail = "hmac takes sha256 or sha512")
	}
	return encode_hex(h, string(buf[:n]))
}

// The IEEE CRC-32 of the bytes of `s`.
crc32 :: proc "contextless" (s: string) -> u32 {
	return hashing.crc32(transmute([]u8)s)
}

// Value-level digest accepting text or bytes inputs.
@(require_results)
digest_value :: proc(h: ^Heap, v: Value, kind: Digest) -> (res: Value, status: Status) {
	if is_text(v) {
		return digest_hex(h, text_of(v), kind)
	}
	if is_bytes(v) {
		return digest_hex(h, string(bytes_of(v)), kind)
	}
	return NULL, fail(h, .Types, .Encode, v)
}

// Value-level HMAC accepting text inputs (`kind` is `.Sha256` or `.Sha512`).
@(require_results)
hmac_value :: proc(h: ^Heap, v, key: Value, kind: Digest) -> (res: Value, status: Status) {
	if !is_text(v) {
		return NULL, fail(h, .Types, .Encode, v)
	}
	if !is_text(key) {
		return NULL, fail(h, .Types, .Encode, key)
	}
	return hmac_hex(h, text_of(v), text_of(key), kind)
}

@(private = "file")
hmac_sha2 :: proc($Ctx: typeid, $BLOCK, $DIGEST: int, $init: proc(ctx: ^Ctx), msg, kb, out: []u8) -> int {
	k0, pad: [BLOCK]u8
	ctx: Ctx
	if len(kb) > BLOCK {
		init(&ctx)
		sha2.update(&ctx, kb)
		sha2.final(&ctx, k0[:DIGEST])
	} else {
		copy(k0[:], kb)
	}
	for i in 0 ..< BLOCK {
		pad[i] = k0[i] ~ 0x36
	}
	inner: [DIGEST]u8
	init(&ctx)
	sha2.update(&ctx, pad[:])
	sha2.update(&ctx, msg)
	sha2.final(&ctx, inner[:])
	for i in 0 ..< BLOCK {
		pad[i] = k0[i] ~ 0x5C
	}
	init(&ctx)
	sha2.update(&ctx, pad[:])
	sha2.update(&ctx, inner[:])
	sha2.final(&ctx, out)
	return DIGEST
}
