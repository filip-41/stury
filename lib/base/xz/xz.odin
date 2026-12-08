package xz

import "base:intrinsics"

// Pure-Odin XZ container decoder (XZ File Format v1.1.0):
// Stream headers/footers, Index verification, stream padding, concatenated streams,
// CRC32 / CRC64-ECMA / SHA-256 / None checks, LZMA2 + Delta filters,
// and strict `max_window_size`, `max_output_size`, and `max_ratio` bomb guards.

DEFAULT_MAX_WINDOW_SIZE :: u64(128 * 1024 * 1024) // 128 MiB

@(private = "file")
FILTER_DELTA :: u64(0x03)
@(private = "file")
FILTER_LZMA2 :: u64(0x21)

@(private = "file")
CHECK_NONE :: u8(0x00)
@(private = "file")
CHECK_CRC32 :: u8(0x01)
@(private = "file")
CHECK_CRC64 :: u8(0x04)
@(private = "file")
CHECK_SHA256 :: u8(0x0A)

Error :: enum u8 {
	None,
	Truncated_Input,
	Bad_Magic,
	Malformed_Header,
	Malformed_Block,
	Malformed_Lzma2,
	Malformed_Lzma,
	Malformed_Index,
	Malformed_Footer,
	Checksum_Mismatch,
	Unsupported_Check,
	Unsupported_Filter,
	Window_Too_Large,
	Output_Limit_Exceeded,
	Out_Of_Memory,
}

Options :: struct {
	// Maximum total decompressed bytes across all streams (0 = unlimited unless `enforce_output_limit` is true).
	max_output_size:      u64,
	// Maximum permitted LZMA2 dictionary size (0 = `DEFAULT_MAX_WINDOW_SIZE`, 128 MiB).
	max_window_size:      u64,
	// Optional maximum expansion ratio `output / input` above a 64 KiB floor (0 = disabled).
	max_ratio:            u64,
	// When true, enforces `max_output_size` even when it is 0.
	enforce_output_limit: bool,
}

@(private = "file")
Index_Record :: struct {
	unpadded_size:     u64,
	uncompressed_size: u64,
}

// Precondition: `len(s) >= 4`.
@(private = "file")
read_u32le :: #force_inline proc "contextless" (s: []u8) -> u32 #no_bounds_check {
	return u32(intrinsics.unaligned_load((^u32le)(raw_data(s))))
}

// Precondition: `len(s) >= 8`.
@(private = "file")
read_u64le :: #force_inline proc "contextless" (s: []u8) -> u64 #no_bounds_check {
	return u64(intrinsics.unaligned_load((^u64le)(raw_data(s))))
}

// Reads an XZ variable-length integer (1..=9 bytes, 7 bits/byte LE, max 63 bits).
@(private = "file")
read_vli :: proc "contextless" (src: []u8, pos: ^int) -> (val: u64, ok: bool) #no_bounds_check {
	for i in 0 ..< 9 {
		if pos^ >= len(src) {
			return 0, false
		}
		b := src[pos^]
		pos^ += 1
		val |= u64(b & 0x7F) << uint(i * 7)
		if (b & 0x80) == 0 {
			return val, true
		}
	}
	return 0, false
}

@(private = "file")
check_size_of :: proc "contextless" (check_type: u8) -> (size: int, supported: bool) {
	switch check_type {
	case CHECK_NONE:   return 0, true
	case CHECK_CRC32:  return 4, true
	case CHECK_CRC64:  return 8, true
	case CHECK_SHA256: return 32, true
	}
	return 0, false
}

@(private = "file")
lzma2_dict_size :: proc "contextless" (prop: u8) -> (size: u64, ok: bool) {
	if prop > 40 {
		return 0, false
	}
	if prop == 40 {
		return 0xFFFFFFFF, true
	}
	return u64(2 | (prop & 1)) << uint((prop / 2) + 11), true
}

@(private = "file")
apply_delta_decode :: proc "contextless" (buf: []u8, dist: int) #no_bounds_check {
	if dist <= 0 || len(buf) <= dist {
		return
	}
	for i in dist ..< len(buf) {
		buf[i] = buf[i] + buf[i - dist]
	}
}

@(private = "file", rodata)
CRC32_TABLE := [256]u32 {
	0x00000000, 0x77073096, 0xEE0E612C, 0x990951BA, 0x076DC419, 0x706AF48F, 0xE963A535, 0x9E6495A3,
	0x0EDB8832, 0x79DCB8A4, 0xE0D5E91E, 0x97D2D988, 0x09B64C2B, 0x7EB17CBD, 0xE7B82D07, 0x90BF1D91,
	0x1DB71064, 0x6AB020F2, 0xF3B97148, 0x84BE41DE, 0x1ADAD47D, 0x6DDDE4EB, 0xF4D4B551, 0x83D385C7,
	0x136C9856, 0x646BA8C0, 0xFD62F97A, 0x8A65C9EC, 0x14015C4F, 0x63066CD9, 0xFA0F3D63, 0x8D080DF5,
	0x3B6E20C8, 0x4C69105E, 0xD56041E4, 0xA2677172, 0x3C03E4D1, 0x4B04D447, 0xD20D85FD, 0xA50AB56B,
	0x35B5A8FA, 0x42B2986C, 0xDBBBC9D6, 0xACBCF940, 0x32D86CE3, 0x45DF5C75, 0xDCD60DCF, 0xABD13D59,
	0x26D930AC, 0x51DE003A, 0xC8D75180, 0xBFD06116, 0x21B4F4B5, 0x56B3C423, 0xCFBA9599, 0xB8BDA50F,
	0x2802B89E, 0x5F058808, 0xC60CD9B2, 0xB10BE924, 0x2F6F7C87, 0x58684C11, 0xC1611DAB, 0xB6662D3D,
	0x76DC4190, 0x01DB7106, 0x98D220BC, 0xEFD5102A, 0x71B18589, 0x06B6B51F, 0x9FBFE4A5, 0xE8B8D433,
	0x7807C9A2, 0x0F00F934, 0x9609A88E, 0xE10E9818, 0x7F6A0DBB, 0x086D3D2D, 0x91646C97, 0xE6635C01,
	0x6B6B51F4, 0x1C6C6162, 0x856530D8, 0xF262004E, 0x6C0695ED, 0x1B01A57B, 0x8208F4C1, 0xF50FC457,
	0x65B0D9C6, 0x12B7E950, 0x8BBEB8EA, 0xFCB9887C, 0x62DD1DDF, 0x15DA2D49, 0x8CD37CF3, 0xFBD44C65,
	0x4DB26158, 0x3AB551CE, 0xA3BC0074, 0xD4BB30E2, 0x4ADFA541, 0x3DD895D7, 0xA4D1C46D, 0xD3D6F4FB,
	0x4369E96A, 0x346ED9FC, 0xAD678846, 0xDA60B8D0, 0x44042D73, 0x33031DE5, 0xAA0A4C5F, 0xDD0D7CC9,
	0x5005713C, 0x270241AA, 0xBE0B1010, 0xC90C2086, 0x5768B525, 0x206F85B3, 0xB966D409, 0xCE61E49F,
	0x5EDEF90E, 0x29D9C998, 0xB0D09822, 0xC7D7A8B4, 0x59B33D17, 0x2EB40D81, 0xB7BD5C3B, 0xC0BA6CAD,
	0xEDB88320, 0x9ABFB3B6, 0x03B6E20C, 0x74B1D29A, 0xEAD54739, 0x9DD277AF, 0x04DB2615, 0x73DC1683,
	0xE3630B12, 0x94643B84, 0x0D6D6A3E, 0x7A6A5AA8, 0xE40ECF0B, 0x9309FF9D, 0x0A00AE27, 0x7D079EB1,
	0xF00F9344, 0x8708A3D2, 0x1E01F268, 0x6906C2FE, 0xF762575D, 0x806567CB, 0x196C3671, 0x6E6B06E7,
	0xFED41B76, 0x89D32BE0, 0x10DA7A5A, 0x67DD4ACC, 0xF9B9DF6F, 0x8EBEEFF9, 0x17B7BE43, 0x60B08ED5,
	0xD6D6A3E8, 0xA1D1937E, 0x38D8C2C4, 0x4FDFF252, 0xD1BB67F1, 0xA6BC5767, 0x3FB506DD, 0x48B2364B,
	0xD80D2BDA, 0xAF0A1B4C, 0x36034AF6, 0x41047A60, 0xDF60EFC3, 0xA867DF55, 0x316E8EEF, 0x4669BE79,
	0xCB61B38C, 0xBC66831A, 0x256FD2A0, 0x5268E236, 0xCC0C7795, 0xBB0B4703, 0x220216B9, 0x5505262F,
	0xC5BA3BBE, 0xB2BD0B28, 0x2BB45A92, 0x5CB36A04, 0xC2D7FFA7, 0xB5D0CF31, 0x2CD99E8B, 0x5BDEAE1D,
	0x9B64C2B0, 0xEC63F226, 0x756AA39C, 0x026D930A, 0x9C0906A9, 0xEB0E363F, 0x72076785, 0x05005713,
	0x95BF4A82, 0xE2B87A14, 0x7BB12BAE, 0x0CB61B38, 0x92D28E9B, 0xE5D5BE0D, 0x7CDCEFB7, 0x0BDBDF21,
	0x86D3D2D4, 0xF1D4E242, 0x68DDB3F8, 0x1FDA836E, 0x81BE16CD, 0xF6B9265B, 0x6FB077E1, 0x18B74777,
	0x88085AE6, 0xFF0F6A70, 0x66063BCA, 0x11010B5C, 0x8F659EFF, 0xF862AE69, 0x616BFFD3, 0x166CCF45,
	0xA00AE278, 0xD70DD2EE, 0x4E048354, 0x3903B3C2, 0xA7672661, 0xD06016F7, 0x4969474D, 0x3E6E77DB,
	0xAED16A4A, 0xD9D65ADC, 0x40DF0B66, 0x37D83BF0, 0xA9BCAE53, 0xDEBB9EC5, 0x47B2CF7F, 0x30B5FFE9,
	0xBDBDF21C, 0xCABAC28A, 0x53B39330, 0x24B4A3A6, 0xBAD03605, 0xCDD70693, 0x54DE5729, 0x23D967BF,
	0xB3667A2E, 0xC4614AB8, 0x5D681B02, 0x2A6F2B94, 0xB40BBE37, 0xC30C8EA1, 0x5A05DF1B, 0x2D02EF8D,
}

@(private = "file", rodata)
CRC64_XZ_TABLE := [256]u64 {
	0x0000000000000000, 0xB32E4CBE03A75F6F, 0xF4843657A840A05B, 0x47AA7AE9ABE7FF34,
	0x7BD0C384FF8F5E33, 0xC8FE8F3AFC28015C, 0x8F54F5D357CFFE68, 0x3C7AB96D5468A107,
	0xF7A18709FF1EBC66, 0x448FCBB7FCB9E309, 0x0325B15E575E1C3D, 0xB00BFDE054F94352,
	0x8C71448D0091E255, 0x3F5F08330336BD3A, 0x78F572DAA8D1420E, 0xCBDB3E64AB761D61,
	0x7D9BA13851336649, 0xCEB5ED8652943926, 0x891F976FF973C612, 0x3A31DBD1FAD4997D,
	0x064B62BCAEBC387A, 0xB5652E02AD1B6715, 0xF2CF54EB06FC9821, 0x41E11855055BC74E,
	0x8A3A2631AE2DDA2F, 0x39146A8FAD8A8540, 0x7EBE1066066D7A74, 0xCD905CD805CA251B,
	0xF1EAE5B551A2841C, 0x42C4A90B5205DB73, 0x056ED3E2F9E22447, 0xB6409F5CFA457B28,
	0xFB374270A266CC92, 0x48190ECEA1C193FD, 0x0FB374270A266CC9, 0xBC9D3899098133A6,
	0x80E781F45DE992A1, 0x33C9CD4A5E4ECDCE, 0x7463B7A3F5A932FA, 0xC74DFB1DF60E6D95,
	0x0C96C5795D7870F4, 0xBFB889C75EDF2F9B, 0xF812F32EF538D0AF, 0x4B3CBF90F69F8FC0,
	0x774606FDA2F72EC7, 0xC4684A43A15071A8, 0x83C230AA0AB78E9C, 0x30EC7C140910D1F3,
	0x86ACE348F355AADB, 0x3582AFF6F0F2F5B4, 0x7228D51F5B150A80, 0xC10699A158B255EF,
	0xFD7C20CC0CDAF4E8, 0x4E526C720F7DAB87, 0x09F8169BA49A54B3, 0xBAD65A25A73D0BDC,
	0x710D64410C4B16BD, 0xC22328FF0FEC49D2, 0x85895216A40BB6E6, 0x36A71EA8A7ACE989,
	0x0ADDA7C5F3C4488E, 0xB9F3EB7BF06317E1, 0xFE5991925B84E8D5, 0x4D77DD2C5823B7BA,
	0x64B62BCAEBC387A1, 0xD7986774E864D8CE, 0x90321D9D438327FA, 0x231C512340247895,
	0x1F66E84E144CD992, 0xAC48A4F017EB86FD, 0xEBE2DE19BC0C79C9, 0x58CC92A7BFAB26A6,
	0x9317ACC314DD3BC7, 0x2039E07D177A64A8, 0x67939A94BC9D9B9C, 0xD4BDD62ABF3AC4F3,
	0xE8C76F47EB5265F4, 0x5BE923F9E8F53A9B, 0x1C4359104312C5AF, 0xAF6D15AE40B59AC0,
	0x192D8AF2BAF0E1E8, 0xAA03C64CB957BE87, 0xEDA9BCA512B041B3, 0x5E87F01B11171EDC,
	0x62FD4976457FBFDB, 0xD1D305C846D8E0B4, 0x96797F21ED3F1F80, 0x2557339FEE9840EF,
	0xEE8C0DFB45EE5D8E, 0x5DA24145464902E1, 0x1A083BACEDAEFDD5, 0xA9267712EE09A2BA,
	0x955CCE7FBA6103BD, 0x267282C1B9C65CD2, 0x61D8F8281221A3E6, 0xD2F6B4961186FC89,
	0x9F8169BA49A54B33, 0x2CAF25044A02145C, 0x6B055FEDE1E5EB68, 0xD82B1353E242B407,
	0xE451AA3EB62A1500, 0x577FE680B58D4A6F, 0x10D59C691E6AB55B, 0xA3FBD0D71DCDEA34,
	0x6820EEB3B6BBF755, 0xDB0EA20DB51CA83A, 0x9CA4D8E41EFB570E, 0x2F8A945A1D5C0861,
	0x13F02D374934A966, 0xA0DE61894A93F609, 0xE7741B60E174093D, 0x545A57DEE2D35652,
	0xE21AC88218962D7A, 0x5134843C1B317215, 0x169EFED5B0D68D21, 0xA5B0B26BB371D24E,
	0x99CA0B06E7197349, 0x2AE447B8E4BE2C26, 0x6D4E3D514F59D312, 0xDE6071EF4CFE8C7D,
	0x15BB4F8BE788911C, 0xA6950335E42FCE73, 0xE13F79DC4FC83147, 0x521135624C6F6E28,
	0x6E6B8C0F1807CF2F, 0xDD45C0B11BA09040, 0x9AEFBA58B0476F74, 0x29C1F6E6B3E0301B,
	0xC96C5795D7870F42, 0x7A421B2BD420502D, 0x3DE861C27FC7AF19, 0x8EC62D7C7C60F076,
	0xB2BC941128085171, 0x0192D8AF2BAF0E1E, 0x4638A2468048F12A, 0xF516EEF883EFAE45,
	0x3ECDD09C2899B324, 0x8DE39C222B3EEC4B, 0xCA49E6CB80D9137F, 0x7967AA75837E4C10,
	0x451D1318D716ED17, 0xF6335FA6D4B1B278, 0xB199254F7F564D4C, 0x02B769F17CF11223,
	0xB4F7F6AD86B4690B, 0x07D9BA1385133664, 0x4073C0FA2EF4C950, 0xF35D8C442D53963F,
	0xCF273529793B3738, 0x7C0979977A9C6857, 0x3BA3037ED17B9763, 0x888D4FC0D2DCC80C,
	0x435671A479AAD56D, 0xF0783D1A7A0D8A02, 0xB7D247F3D1EA7536, 0x04FC0B4DD24D2A59,
	0x3886B22086258B5E, 0x8BA8FE9E8582D431, 0xCC0284772E652B05, 0x7F2CC8C92DC2746A,
	0x325B15E575E1C3D0, 0x8175595B76469CBF, 0xC6DF23B2DDA1638B, 0x75F16F0CDE063CE4,
	0x498BD6618A6E9DE3, 0xFAA59ADF89C9C28C, 0xBD0FE036222E3DB8, 0x0E21AC88218962D7,
	0xC5FA92EC8AFF7FB6, 0x76D4DE52895820D9, 0x317EA4BB22BFDFED, 0x8250E80521188082,
	0xBE2A516875702185, 0x0D041DD676D77EEA, 0x4AAE673FDD3081DE, 0xF9802B81DE97DEB1,
	0x4FC0B4DD24D2A599, 0xFCEEF8632775FAF6, 0xBB44828A8C9205C2, 0x086ACE348F355AAD,
	0x34107759DB5DFBAA, 0x873E3BE7D8FAA4C5, 0xC094410E731D5BF1, 0x73BA0DB070BA049E,
	0xB86133D4DBCC19FF, 0x0B4F7F6AD86B4690, 0x4CE50583738CB9A4, 0xFFCB493D702BE6CB,
	0xC3B1F050244347CC, 0x709FBCEE27E418A3, 0x3735C6078C03E797, 0x841B8AB98FA4B8F8,
	0xADDA7C5F3C4488E3, 0x1EF430E13FE3D78C, 0x595E4A08940428B8, 0xEA7006B697A377D7,
	0xD60ABFDBC3CBD6D0, 0x6524F365C06C89BF, 0x228E898C6B8B768B, 0x91A0C532682C29E4,
	0x5A7BFB56C35A3485, 0xE955B7E8C0FD6BEA, 0xAEFFCD016B1A94DE, 0x1DD181BF68BDCBB1,
	0x21AB38D23CD56AB6, 0x9285746C3F7235D9, 0xD52F0E859495CAED, 0x6601423B97329582,
	0xD041DD676D77EEAA, 0x636F91D96ED0B1C5, 0x24C5EB30C5374EF1, 0x97EBA78EC690119E,
	0xAB911EE392F8B099, 0x18BF525D915FEFF6, 0x5F1528B43AB810C2, 0xEC3B640A391F4FAD,
	0x27E05A6E926952CC, 0x94CE16D091CE0DA3, 0xD3646C393A29F297, 0x604A2087398EADF8,
	0x5C3099EA6DE60CFF, 0xEF1ED5546E415390, 0xA8B4AFBDC5A6ACA4, 0x1B9AE303C601F3CB,
	0x56ED3E2F9E224471, 0xE5C372919D851B1E, 0xA26908783662E42A, 0x114744C635C5BB45,
	0x2D3DFDAB61AD1A42, 0x9E13B115620A452D, 0xD9B9CBFCC9EDBA19, 0x6A978742CA4AE576,
	0xA14CB926613CF817, 0x1262F598629BA778, 0x55C88F71C97C584C, 0xE6E6C3CFCADB0723,
	0xDA9C7AA29EB3A624, 0x69B2361C9D14F94B, 0x2E184CF536F3067F, 0x9D36004B35545910,
	0x2B769F17CF112238, 0x9858D3A9CCB67D57, 0xDFF2A94067518263, 0x6CDCE5FE64F6DD0C,
	0x50A65C93309E7C0B, 0xE388102D33392364, 0xA4226AC498DEDC50, 0x170C267A9B79833F,
	0xDCD7181E300F9E5E, 0x6FF954A033A8C131, 0x28532E49984F3E05, 0x9B7D62F79BE8616A,
	0xA707DB9ACF80C06D, 0x14299724CC279F02, 0x5383EDCD67C06036, 0xE0ADA17364673F59,
}

@(private = "file")
xz_crc32 :: proc "contextless" (data: []u8) -> u32 #no_bounds_check {
	crc := u32(0xFFFFFFFF)
	for b in data {
		crc = (crc >> 8) ~ CRC32_TABLE[(crc ~ u32(b)) & 0xFF]
	}
	return ~crc
}

@(private = "file")
xz_crc64 :: proc "contextless" (data: []u8) -> u64 #no_bounds_check {
	crc := ~u64(0)
	for b in data {
		crc = (crc >> 8) ~ CRC64_XZ_TABLE[(crc ~ u64(b)) & 0xFF]
	}
	return ~crc
}

@(private = "file", rodata)
SHA256_K := [64]u32 {
	0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
	0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
	0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
	0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
	0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
	0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
	0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
	0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
}

@(private = "file")
rotr32 :: #force_inline proc "contextless" (x: u32, r: uint) -> u32 {
	return (x >> r) | (x << (32 - r))
}

@(private = "file")
sha256_block :: proc "contextless" (h: ^[8]u32, blk: []u8) #no_bounds_check {
	w: [64]u32 = ---
	for i in 0 ..< 16 {
		o := i * 4
		w[i] = (u32(blk[o]) << 24) | (u32(blk[o + 1]) << 16) | (u32(blk[o + 2]) << 8) | u32(blk[o + 3])
	}
	for i in 16 ..< 64 {
		s0 := rotr32(w[i - 15], 7) ~ rotr32(w[i - 15], 18) ~ (w[i - 15] >> 3)
		s1 := rotr32(w[i - 2], 17) ~ rotr32(w[i - 2], 19) ~ (w[i - 2] >> 10)
		w[i] = w[i - 16] + s0 + w[i - 7] + s1
	}

	a, b, c, d, e, f, g, hh := h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7]
	for i in 0 ..< 64 {
		S1 := rotr32(e, 6) ~ rotr32(e, 11) ~ rotr32(e, 25)
		ch := (e & f) ~ ((~e) & g)
		t1 := hh + S1 + ch + SHA256_K[i] + w[i]
		S0 := rotr32(a, 2) ~ rotr32(a, 13) ~ rotr32(a, 22)
		maj := (a & b) ~ (a & c) ~ (b & c)
		t2 := S0 + maj

		hh = g
		g = f
		f = e
		e = d + t1
		d = c
		c = b
		b = a
		a = t1 + t2
	}
	h[0] += a
	h[1] += b
	h[2] += c
	h[3] += d
	h[4] += e
	h[5] += f
	h[6] += g
	h[7] += hh
}

@(private = "file")
xz_sha256 :: proc "contextless" (data: []u8) -> [32]u8 #no_bounds_check {
	h := [8]u32 {
		0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
		0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
	}
	pos := 0
	for len(data) - pos >= 64 {
		sha256_block(&h, data[pos : pos + 64])
		pos += 64
	}
	tail: [64]u8
	rem := len(data) - pos
	if rem > 0 {
		intrinsics.mem_copy_non_overlapping(raw_data(tail[:]), raw_data(data)[pos:], rem)
	}
	tail[rem] = 0x80
	if rem >= 56 {
		sha256_block(&h, tail[:])
		tail = {}
	}
	bit_len := u64(len(data)) * 8
	for i in 0 ..< 8 {
		tail[56 + i] = u8(bit_len >> uint(56 - i * 8))
	}
	sha256_block(&h, tail[:])

	out: [32]u8
	for i in 0 ..< 8 {
		v := h[i]
		out[i * 4 + 0] = u8(v >> 24)
		out[i * 4 + 1] = u8(v >> 16)
		out[i * 4 + 2] = u8(v >> 8)
		out[i * 4 + 3] = u8(v)
	}
	return out
}

@(private = "file")
verify_block_check :: proc "contextless" (check_type: u8, data: []u8, stored: []u8) -> bool {
	switch check_type {
	case CHECK_NONE:
		return true
	case CHECK_CRC32:
		return len(stored) == 4 && xz_crc32(data) == read_u32le(stored)
	case CHECK_CRC64:
		return len(stored) == 8 && xz_crc64(data) == read_u64le(stored)
	case CHECK_SHA256:
		if len(stored) != 32 {
			return false
		}
		digest := xz_sha256(data)
		for i in 0 ..< 32 {
			if digest[i] != stored[i] {
				return false
			}
		}
		return true
	}
	return false
}

// Decompresses one or more concatenated XZ streams from `src` into a newly allocated slice.
@(require_results)
decompress :: proc(src: []u8, opts := Options{}, allocator := context.allocator) -> (out: []u8, err: Error) {
	buf := make([dynamic]u8, allocator)
	err = decompress_into(&buf, src, opts, allocator)
	if err != .None {
		delete(buf)
		return nil, err
	}
	shrink(&buf)
	return buf[:], .None
}

// Decompresses one or more concatenated XZ streams from `src`, appending into `out`.
// On error, `out` is truncated back to its initial length and all scratch memory is freed.
@(require_results)
decompress_into :: proc(out: ^[dynamic]u8, src: []u8, opts := Options{}, scratch_allocator := context.allocator) -> (err: Error) {
	if len(src) == 0 {
		return .Truncated_Input
	}
	init_len := len(out^)
	defer if err != .None {
		resize(out, init_len)
	}

	has_limit := opts.enforce_output_limit || opts.max_output_size > 0
	eff_limit := opts.max_output_size
	if opts.max_ratio > 0 {
		RATIO_FLOOR :: u64(64 * 1024)
		ratio_cap: u64
		if u64(len(src)) > max(u64) / opts.max_ratio {
			ratio_cap = max(u64)
		} else {
			ratio_cap = max(u64(len(src)) * opts.max_ratio, RATIO_FLOOR)
		}
		if !has_limit || ratio_cap < eff_limit {
			eff_limit = ratio_cap
			has_limit = true
		}
	}
	max_total: u64
	if has_limit {
		if eff_limit > max(u64) - u64(init_len) {
			max_total = max(u64)
		} else {
			max_total = u64(init_len) + eff_limit
		}
	}
	max_win := opts.max_window_size if opts.max_window_size > 0 else DEFAULT_MAX_WINDOW_SIZE

	lzma_st, aerr := new(Lzma_State, scratch_allocator)
	if aerr != nil || lzma_st == nil {
		return .Out_Of_Memory
	}
	defer free(lzma_st, scratch_allocator)

	records := make([dynamic]Index_Record, scratch_allocator)
	defer delete(records)

	pos := 0
	for pos < len(src) {
		// 1. Stream Header (12 bytes).
		if len(src) - pos < 12 {
			return .Truncated_Input
		}
		if src[pos] != 0xFD || src[pos + 1] != '7' || src[pos + 2] != 'z' ||
			src[pos + 3] != 'X' || src[pos + 4] != 'Z' || src[pos + 5] != 0x00 {
			return .Bad_Magic
		}
		flags := src[pos + 6 : pos + 8]
		hdr_crc := read_u32le(src[pos + 8 : pos + 12])
		if xz_crc32(flags) != hdr_crc {
			return .Checksum_Mismatch
		}
		if flags[0] != 0x00 || (flags[1] & 0xF0) != 0 {
			return .Malformed_Header
		}
		check_type := flags[1] & 0x0F
		check_sz, check_ok := check_size_of(check_type)
		if !check_ok {
			return .Unsupported_Check
		}
		pos += 12

		clear(&records)

		// 2. Decode Blocks until `0x00` Index indicator.
		for {
			if pos >= len(src) {
				return .Truncated_Input
			}
			hdr_sz_enc := src[pos]
			if hdr_sz_enc == 0x00 {
				break
			}
			hdr_sz := (int(hdr_sz_enc) + 1) * 4
			if len(src) - pos < hdr_sz { return .Truncated_Input }
			hdr := src[pos : pos + hdr_sz]
			if xz_crc32(hdr[:hdr_sz - 4]) != read_u32le(hdr[hdr_sz - 4:]) { return .Checksum_Mismatch }
			pos += hdr_sz

			bflags := hdr[1]
			if (bflags & 0x3C) != 0 { return .Malformed_Block }
			num_filters := int(bflags & 0x03) + 1
			has_comp_sz := (bflags & 0x40) != 0
			has_uncomp_sz := (bflags & 0x80) != 0

			hp := 2
			hdr_end := hdr_sz - 4
			decl_comp_sz, decl_uncomp_sz := u64(0), u64(0)
			if has_comp_sz {
				v, ok := read_vli(hdr[:hdr_end], &hp)
				if !ok || v == 0 { return .Malformed_Block }
				if v > u64(len(src) - pos) { return .Truncated_Input }
				decl_comp_sz = v
			}
			if has_uncomp_sz {
				v, ok := read_vli(hdr[:hdr_end], &hp)
				if !ok { return .Malformed_Block }
				decl_uncomp_sz = v
				if has_limit && (decl_uncomp_sz > max_total || u64(len(out^)) > max_total - decl_uncomp_sz) {
					return .Output_Limit_Exceeded
				}
			}

			// Parse filter chain (up to 4 filters; last MUST be LZMA2, preceding may be Delta).
			delta_dists: [3]int
			n_deltas := 0
			dict_size := u64(0)
			for fi in 0 ..< num_filters {
				fid, fok := read_vli(hdr[:hdr_end], &hp)
				psz, pok := read_vli(hdr[:hdr_end], &hp)
				if !fok || !pok || psz > u64(hdr_end - hp) { return .Malformed_Block }
				props := hdr[hp : hp + int(psz)]
				hp += int(psz)
				if fi == num_filters - 1 {
					if fid != FILTER_LZMA2 { return .Unsupported_Filter }
					if len(props) != 1 { return .Malformed_Block }
					ds, dok := lzma2_dict_size(props[0])
					if !dok { return .Malformed_Block }
					if ds > max_win { return .Window_Too_Large }
					dict_size = ds
				} else {
					if fid != FILTER_DELTA { return .Unsupported_Filter }
					if len(props) != 1 || n_deltas >= len(delta_dists) { return .Malformed_Block }
					delta_dists[n_deltas] = int(props[0]) + 1
					n_deltas += 1
				}
			}
			for hp < hdr_end {
				if hdr[hp] != 0 { return .Malformed_Block }
				hp += 1
			}

			// Decode LZMA2 payload.
			comp_start, block_out_start := pos, len(out^)
			if lerr := lzma2_decode(lzma_st, src, &pos, dict_size, out, has_limit, max_total); lerr != .None {
				return lerr
			}
			comp_len := u64(pos - comp_start)
			uncomp_len := u64(len(out^) - block_out_start)
			if (has_comp_sz && comp_len != decl_comp_sz) || (has_uncomp_sz && uncomp_len != decl_uncomp_sz) {
				return .Malformed_Block
			}

			// Apply Delta filters in reverse filter-chain order.
			if n_deltas > 0 {
				block_slice := out^[block_out_start:]
				for di := n_deltas - 1; di >= 0; di -= 1 {
					apply_delta_decode(block_slice, delta_dists[di])
				}
			}

			// Block padding (0..=3 zero bytes to 4-byte multiple of `comp_len`) and integrity check.
			pad := int((4 - (comp_len & 3)) & 3)
			if len(src) - pos < pad + check_sz { return .Truncated_Input }
			for k in 0 ..< pad {
				if src[pos + k] != 0 { return .Malformed_Block }
			}
			pos += pad
			if check_sz > 0 {
				stored_check := src[pos : pos + check_sz]
				pos += check_sz
				if !verify_block_check(check_type, out^[block_out_start:], stored_check) {
					return .Checksum_Mismatch
				}
			}

			unpadded := u64(hdr_sz) + comp_len + u64(check_sz)
			old_rec := len(records)
			if _, rerr := append(&records, Index_Record{unpadded_size = unpadded, uncompressed_size = uncomp_len}); rerr != nil || len(records) != old_rec + 1 {
				return .Out_Of_Memory
			}
		}

		// 3. Index (starts at 0x00 indicator).
		index_start := pos
		pos += 1
		num_rec, nrok := read_vli(src, &pos)
		if !nrok || num_rec != u64(len(records)) { return .Malformed_Index }
		for rec in records {
			up, uok := read_vli(src, &pos)
			uc, cok := read_vli(src, &pos)
			if !uok || !cok || up != rec.unpadded_size || uc != rec.uncompressed_size {
				return .Malformed_Index
			}
		}
		for (pos - index_start) & 3 != 0 {
			if pos >= len(src) { return .Truncated_Input }
			if src[pos] != 0 { return .Malformed_Index }
			pos += 1
		}
		if len(src) - pos < 4 { return .Truncated_Input }
		if xz_crc32(src[index_start:pos]) != read_u32le(src[pos : pos + 4]) { return .Checksum_Mismatch }
		pos += 4
		index_len := u64(pos - index_start)

		// 4. Stream Footer (12 bytes).
		if len(src) - pos < 12 { return .Truncated_Input }
		ftr := src[pos : pos + 12]
		pos += 12
		if ftr[10] != 'Y' || ftr[11] != 'Z' { return .Malformed_Footer }
		if xz_crc32(ftr[4:10]) != read_u32le(ftr[0:4]) { return .Checksum_Mismatch }
		if (u64(read_u32le(ftr[4:8])) + 1) * 4 != index_len || ftr[8] != flags[0] || ftr[9] != flags[1] {
			return .Malformed_Footer
		}

		// 5. Optional 4-byte Stream Padding words (`0x00000000`) between/after concatenated streams.
		for pos < len(src) && src[pos] == 0x00 {
			if len(src) - pos < 4 || src[pos + 1] != 0 || src[pos + 2] != 0 || src[pos + 3] != 0 {
				return .Malformed_Footer
			}
			pos += 4
		}
	}

	return .None
}
