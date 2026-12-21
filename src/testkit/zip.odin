package testkit

import "core:encoding/endian"
import "core:hash"

Stored_Zip_Entry :: struct {
	name: string,
	data: string,
}

// Builds a minimal uncompressed (STORE) ZIP archive for hand-crafted XLSX/ODS test fixtures.
build_stored_zip :: proc(entries: []Stored_Zip_Entry, allocator := context.allocator) -> []u8 {
	put16 :: proc(buf: []u8, pos: ^int, v: u16) {
		endian.put_u16(buf[pos^:], .Little, v)
		pos^ += 2
	}
	put32 :: proc(buf: []u8, pos: ^int, v: u32) {
		endian.put_u32(buf[pos^:], .Little, v)
		pos^ += 4
	}
	put_bytes :: proc(buf: []u8, pos: ^int, raw: []u8) {
		pos^ += copy(buf[pos^:], raw)
	}

	cd_off := 0
	cd_len := 0
	for e in entries {
		cd_off += 30 + len(e.name) + len(e.data)
		cd_len += 46 + len(e.name)
	}
	out := make([]u8, cd_off + cd_len + 22, allocator)
	lp := 0
	cp := cd_off

	for e in entries {
		off := u32(lp)
		raw := transmute([]u8)e.data
		crc := hash.crc32(raw)
		sz := u32(len(raw))
		name := transmute([]u8)e.name

		put32(out, &lp, 0x04034b50)
		put16(out, &lp, 20); put16(out, &lp, 0); put16(out, &lp, 0); put16(out, &lp, 0); put16(out, &lp, 0)
		put32(out, &lp, crc); put32(out, &lp, sz); put32(out, &lp, sz)
		put16(out, &lp, u16(len(name))); put16(out, &lp, 0)
		put_bytes(out, &lp, name)
		put_bytes(out, &lp, raw)

		put32(out, &cp, 0x02014b50)
		put16(out, &cp, 20); put16(out, &cp, 20)
		put16(out, &cp, 0); put16(out, &cp, 0); put16(out, &cp, 0); put16(out, &cp, 0)
		put32(out, &cp, crc); put32(out, &cp, sz); put32(out, &cp, sz)
		put16(out, &cp, u16(len(name)))
		put16(out, &cp, 0); put16(out, &cp, 0); put16(out, &cp, 0); put16(out, &cp, 0)
		put32(out, &cp, 0); put32(out, &cp, off)
		put_bytes(out, &cp, name)
	}

	put32(out, &cp, 0x06054b50)
	put16(out, &cp, 0); put16(out, &cp, 0)
	put16(out, &cp, u16(len(entries))); put16(out, &cp, u16(len(entries)))
	put32(out, &cp, u32(cd_len)); put32(out, &cp, u32(cd_off))
	put16(out, &cp, 0)
	return out
}
