#+build darwin
package host

import "core:c"
import "core:os"

foreign import libc "system:System"

@(private = "file")
foreign libc {
	sysctlbyname :: proc(name: cstring, oldp: rawptr, oldlenp: ^c.size_t, newp: rawptr, newlen: c.size_t) -> c.int ---
}

@(private = "file")
sysctl_u32 :: proc "contextless" (name: cstring) -> (val: u32, ok: bool) {
	v: u32
	size := c.size_t(size_of(u32))
	if sysctlbyname(name, &v, &size, nil, 0) != 0 || size != size_of(u32) {
		return 0, false
	}
	return v, true
}

@(private = "file")
format_perflevel_key :: proc "contextless" (buf: ^[64]u8, idx: u32, suffix: string) -> cstring {
	off := copy(buf[:], "hw.perflevel")
	if idx >= 10 {
		buf[off] = u8('0' + idx / 10)
		off += 1
	}
	buf[off] = u8('0' + idx % 10)
	off += 1
	off += copy(buf[off:], suffix)
	buf[off] = 0
	return cstring(&buf[0])
}

// Sums logical CPUs across every Darwin perflevel not named `"Efficiency"` (e.g. Performance on
// M1-M4, Super + Performance on M5 Pro/Max). Returns `(0, false)` when sysctl is unavailable.
@(private = "file")
darwin_non_efficiency_cpus :: proc "contextless" () -> (int, bool) {
	levels, lok := sysctl_u32("hw.nperflevels")
	if !lok || levels == 0 || levels > 32 {
		return 0, false
	}
	total := 0
	key_buf, name_buf: [64]u8
	for i in u32(0) ..< levels {
		size := c.size_t(len(name_buf))
		if sysctlbyname(format_perflevel_key(&key_buf, i, ".name"), &name_buf[0], &size, nil, 0) != 0 {
			return 0, false
		}
		n := int(size)
		for n > 0 && name_buf[n - 1] == 0 {
			n -= 1
		}
		if string(name_buf[:n]) == "Efficiency" {
			continue
		}
		cnt, cok := sysctl_u32(format_perflevel_key(&key_buf, i, ".logicalcpu"))
		if !cok {
			return 0, false
		}
		total += int(cnt)
	}
	return total, total > 0
}

// Returns the number of non-Efficiency CPU cores available to this process on Darwin (always >= 1).
effective_core_count :: proc() -> int {
	host_cores := max(os.get_processor_core_count(), 1)
	if n, ok := darwin_non_efficiency_cpus(); ok {
		return max(min(n, host_cores), 1)
	}
	return host_cores
}
