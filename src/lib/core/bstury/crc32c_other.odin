#+build !arm64
#+build !amd64
package bstury

@(private, require_results)
crc32c_hw_available :: #force_inline proc "contextless" () -> bool {
	return false
}

@(private, require_results)
crc32c_hw :: proc "contextless" (data: []u8) -> u32 {
	return ~crc32c_sw_update(0xFFFF_FFFF, data)
}
