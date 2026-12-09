#+build windows
package tape

import "base:intrinsics"
import "core:sys/windows"

// OS virtual memory reservation for large `Document.nodes` buffers on Windows.
//
// `nodes_reserve` reserves address space with `MEM_RESERVE` / `PAGE_NOACCESS`, `nodes_commit` commits in 2 MiB steps
// with `MEM_COMMIT` / `PAGE_READWRITE`, `nodes_trim_tail` decommits unused committed tail pages (or releases the whole
// reservation when `used <= 0`), and `nodes_unmap` releases the full region via `MEM_RELEASE`.

@(private = "file")
COMMIT_STEP :: 2 << 20

@(private = "file")
cached_page_size: int

@(private, require_results)
nodes_page_size :: proc "contextless" () -> int {
	if p := intrinsics.atomic_load_explicit(&cached_page_size, .Relaxed); p > 0 {
		return p
	}
	info: windows.SYSTEM_INFO
	windows.GetSystemInfo(&info)
	p := int(info.dwPageSize)
	if p < 4096 || (p & (p - 1)) != 0 {
		p = 4096
	}
	intrinsics.atomic_store_explicit(&cached_page_size, p, .Relaxed)
	return p
}

// Reserves virtual address space for up to `max_nodes` nodes via `VirtualAlloc(..., MEM_RESERVE, PAGE_NOACCESS)`.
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
		addr := windows.VirtualAlloc(nil, windows.SIZE_T(bytes), windows.MEM_RESERVE, windows.PAGE_NOACCESS)
		if addr == nil {
			return nil, 0, false
		}
		return ([^]Node)(addr)[:max_nodes], bytes, true
	}
}

// Commits pages in `buf` through at least `need_nodes` in stepped chunks (`COMMIT_STEP`), falling back to exact
// page-aligned commit if a stepped commit hits the commit limit. `committed_bytes` must be non-nil and non-negative
// when `need_nodes > 0`.
@(require_results)
nodes_commit :: proc "contextless" (buf: []Node, committed_bytes: ^int, need_nodes: int) -> bool {
	if need_nodes <= 0 {
		return true
	}
	if raw_data(buf) == nil || committed_bytes == nil || need_nodes > len(buf) {
		return false
	}
	page := nodes_page_size()
	if page <= 0 || len(buf) > max(int) / size_of(Node) {
		return false
	}
	need_bytes, need_ok := align_up(need_nodes * size_of(Node), page)
	max_bytes, max_ok := align_up(len(buf) * size_of(Node), page)
	if !need_ok || !max_ok || need_bytes == 0 || need_bytes > max_bytes {
		return false
	}
	cur := committed_bytes^
	if cur < 0 {
		return false
	}
	if need_bytes <= cur {
		return true
	}
	target := need_bytes
	if max_bytes - cur >= COMMIT_STEP {
		step, ok := align_up(cur + COMMIT_STEP, page)
		if ok && step > target {
			target = min(step, max_bytes)
		}
	} else {
		target = max_bytes
	}
	base := ([^]u8)(raw_data(buf))
	if windows.VirtualAlloc(base[cur:], windows.SIZE_T(target - cur), windows.MEM_COMMIT, windows.PAGE_READWRITE) == nil {
		if target == need_bytes {
			return false
		}
		if windows.VirtualAlloc(base[cur:], windows.SIZE_T(need_bytes - cur), windows.MEM_COMMIT, windows.PAGE_READWRITE) == nil {
			return false
		}
		target = need_bytes
	}
	committed_bytes^ = target
	return true
}

// Decommits unused committed pages past `used_nodes`, or releases the entire reservation when `used <= 0`.
// When `committed_bytes <= 0`, decommits through `reserved_bytes`. `MEM_DECOMMIT` releases physical commit charge
// while keeping the virtual address reservation until `nodes_unmap` calls `MEM_RELEASE`.
@(require_results)
nodes_trim_tail :: proc "contextless" (buf: []Node, used_nodes, reserved_bytes: int, committed_bytes := 0) -> []Node {
	p := raw_data(buf)
	if p == nil || reserved_bytes <= 0 {
		return nil
	}
	used := min(used_nodes, len(buf))
	if used <= 0 {
		_ = windows.VirtualFree(p, 0, windows.MEM_RELEASE)
		return nil
	}
	aligned_used := nodes_mapped_bytes(used)
	decommit_end := min(committed_bytes, reserved_bytes) if committed_bytes > 0 else reserved_bytes
	if aligned_used > 0 && aligned_used < decommit_end {
		base := ([^]u8)(p)
		_ = windows.VirtualFree(base[aligned_used:], windows.SIZE_T(decommit_end - aligned_used), windows.MEM_DECOMMIT)
	}
	return buf[:used]
}

// Releases the virtual memory reservation backing `nodes` via `VirtualFree(..., 0, MEM_RELEASE)`.
// `raw_data(nodes)` must be the exact base pointer returned by `nodes_reserve` (or nil).
nodes_unmap :: proc "contextless" (nodes: []Node) {
	if p := raw_data(nodes); p != nil {
		_ = windows.VirtualFree(p, 0, windows.MEM_RELEASE)
	}
}
