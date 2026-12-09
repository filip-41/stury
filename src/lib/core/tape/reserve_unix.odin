#+build linux, darwin, freebsd, openbsd, netbsd
package tape

import "base:intrinsics"
import "core:c"
import "core:sys/posix"

// OS virtual memory reservation for large `Document.nodes` buffers on Unix platforms.
//
// `nodes_reserve` reserves a contiguous virtual address range (`MAP_PRIVATE | MAP_ANON`, plus Linux `MAP_NORESERVE`)
// so `Builder` can grow its node buffer in place without copying, then `nodes_trim_tail` unmaps the unused
// page-aligned tail and `nodes_unmap` releases the kept pages when `destroy_document` runs.

when ODIN_OS == .Linux {
	// Linux `MAP_NORESERVE` bit (`1 << 14`), matching `core:sys/linux.Map_Flags_Bits.NORESERVE` on amd64, arm64, riscv64.
	@(private = "file")
	LINUX_MAP_NORESERVE :: c.int(0x4000)

	// Linux `MADV_HUGEPAGE` advice (`14`), matching `core:sys/linux.MAdvice.HUGEPAGE` on amd64, arm64, riscv64.
	@(private = "file")
	LINUX_MADV_HUGEPAGE :: c.int(14)

	foreign import libc "system:c"

	@(default_calling_convention = "c")
	foreign libc {
		@(private = "file", link_name = "madvise")
		linux_madvise :: proc(addr: rawptr, length: c.size_t, advice: c.int) -> c.int ---
	}
}

@(private = "file")
cached_page_size: int

@(private, require_results)
nodes_page_size :: proc "contextless" () -> int {
	if p := intrinsics.atomic_load_explicit(&cached_page_size, .Relaxed); p > 0 {
		return p
	}
	p := int(posix.sysconf(._PAGESIZE))
	if p < 4096 || (p & (p - 1)) != 0 {
		p = 4096
	}
	intrinsics.atomic_store_explicit(&cached_page_size, p, .Relaxed)
	return p
}

// Reserves virtual address space for up to `max_nodes` nodes via anonymous `mmap`.
@(require_results)
nodes_reserve :: proc "contextless" (max_nodes: int) -> (buf: []Node, reserved_bytes: int, ok: bool) {
	when size_of(uintptr) < 8 {
		_ = max_nodes
		return nil, 0, false
	} else {
		bytes := nodes_mapped_bytes(max_nodes)
		if bytes <= 0 {
			return nil, 0, false
		}
		flags := posix.Map_Flags{.PRIVATE, .ANONYMOUS}
		when ODIN_OS == .Linux {
			flags = transmute(posix.Map_Flags)(transmute(c.int)flags | LINUX_MAP_NORESERVE)
		}
		addr := posix.mmap(nil, c.size_t(bytes), {.READ, .WRITE}, flags)
		if addr == nil || addr == posix.MAP_FAILED {
			return nil, 0, false
		}
		when ODIN_OS == .Linux {
			_ = linux_madvise(addr, c.size_t(bytes), LINUX_MADV_HUGEPAGE)
		}
		return ([^]Node)(addr)[:max_nodes], bytes, true
	}
}

// Checks that at least `need_nodes` of a reserved `buf` are readable and writable. On Unix the mapping is already
// `PROT_READ | PROT_WRITE` (demand-paged by the kernel), so this only validates bounds and updates `committed_bytes`
// (which must be non-nil when `need_nodes > 0`) without syscalls.
@(require_results)
nodes_commit :: proc "contextless" (buf: []Node, committed_bytes: ^int, need_nodes: int) -> bool {
	if need_nodes <= 0 {
		return true
	}
	if raw_data(buf) == nil || committed_bytes == nil || need_nodes > len(buf) {
		return false
	}
	max_bytes := nodes_mapped_bytes(len(buf))
	need_bytes := nodes_mapped_bytes(need_nodes)
	if need_bytes == 0 || need_bytes > max_bytes {
		return false
	}
	if need_bytes > committed_bytes^ {
		committed_bytes^ = need_bytes
	}
	return true
}

// Unmaps the page-aligned unused tail past `used_nodes` from a `reserved_bytes` mapping, returning `buf[:used]`.
// `buf` must start at the page-aligned base returned by `nodes_reserve` and `reserved_bytes` must be its exact mapped
// length. When `used <= 0`, unmaps all `reserved_bytes` and returns `nil`.
@(require_results)
nodes_trim_tail :: proc "contextless" (buf: []Node, used_nodes, reserved_bytes: int, committed_bytes := 0) -> []Node {
	_ = committed_bytes
	p := raw_data(buf)
	if p == nil || reserved_bytes <= 0 {
		return nil
	}
	used := min(used_nodes, len(buf))
	if used <= 0 {
		_ = posix.munmap(p, c.size_t(reserved_bytes))
		return nil
	}
	aligned_used := nodes_mapped_bytes(used)
	if aligned_used > 0 && aligned_used < reserved_bytes {
		base := ([^]u8)(p)
		_ = posix.munmap(base[aligned_used:], c.size_t(reserved_bytes - aligned_used))
	}
	return buf[:used]
}

// Releases a tail-trimmed mapped node slice via `munmap`. Sizes the unmap from `len(nodes)` via `nodes_mapped_bytes`,
// so callers must not shorten a `.Mapped_Nodes` slice without calling `nodes_trim_tail` first.
nodes_unmap :: proc "contextless" (nodes: []Node) {
	p := raw_data(nodes)
	if p == nil || len(nodes) == 0 {
		return
	}
	if size := nodes_mapped_bytes(len(nodes)); size > 0 {
		_ = posix.munmap(p, c.size_t(size))
	}
}
