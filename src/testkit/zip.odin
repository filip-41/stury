package testkit

import "core:encoding/endian"
import "core:hash"

Stored_Zip_Entry :: struct {
	name: string,
	data: string,
}

// Builds a minimal uncompressed (STORE) ZIP archive for hand-crafted XLSX/ODS test fixtures.
build_stored_zip :: proc(entries: []Stored_Zip_Entry, allocator := context.allocator) -> []u8 {
	put16 :: proc(buf: ^[dynamic]u8, v: u16) {
		tmp: [2]u8
		endian.put_u16(tmp[:], .Little, v)
		append(buf, ..tmp[:])
	}
	put32 :: proc(buf: ^[dynamic]u8, v: u32) {
		tmp: [4]u8
		endian.put_u32(tmp[:], .Little, v)
		append(buf, ..tmp[:])
	}

	out := make([dynamic]u8, 0, 4096, allocator)
	cd := make([dynamic]u8, 0, 1024, allocator)
	defer delete(cd)

	for e in entries {
		off := u32(len(out))
		raw := transmute([]u8)e.data
		crc := hash.crc32(raw)
		sz := u32(len(raw))
		put32(&out, 0x04034b50)
		put16(&out, 20); put16(&out, 0); put16(&out, 0); put16(&out, 0); put16(&out, 0)
		put32(&out, crc); put32(&out, sz); put32(&out, sz)
		put16(&out, u16(len(e.name))); put16(&out, 0)
		append(&out, ..transmute([]u8)e.name)
		append(&out, ..raw)

		put32(&cd, 0x02014b50)
		put16(&cd, 20); put16(&cd, 20)
		put16(&cd, 0); put16(&cd, 0); put16(&cd, 0); put16(&cd, 0)
		put32(&cd, crc); put32(&cd, sz); put32(&cd, sz)
		put16(&cd, u16(len(e.name)))
		put16(&cd, 0); put16(&cd, 0); put16(&cd, 0); put16(&cd, 0)
		put32(&cd, 0); put32(&cd, off)
		append(&cd, ..transmute([]u8)e.name)
	}

	cd_off := u32(len(out))
	append(&out, ..cd[:])
	put32(&out, 0x06054b50)
	put16(&out, 0); put16(&out, 0)
	put16(&out, u16(len(entries))); put16(&out, u16(len(entries)))
	put32(&out, u32(len(cd))); put32(&out, cd_off)
	put16(&out, 0)
	return out[:]
}
