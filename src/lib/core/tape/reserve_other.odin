#+build !linux
#+build !darwin
#+build !freebsd
#+build !openbsd
#+build !netbsd
#+build !windows
package tape

// Fallback for targets without OS virtual memory reservation: `nodes_reserve` reports unavailable
// so callers use `runtime.Allocator`.

@(private, require_results)
nodes_page_size :: proc "contextless" () -> int {
	return 0
}

@(require_results)
nodes_reserve :: proc "contextless" (max_nodes: int) -> (buf: []Node, reserved_bytes: int, ok: bool) {
	_ = max_nodes
	return nil, 0, false
}

@(require_results)
nodes_commit :: proc "contextless" (buf: []Node, committed_bytes: ^int, need_nodes: int) -> bool {
	_ = buf
	_ = committed_bytes
	return need_nodes <= 0
}

@(require_results)
nodes_trim_tail :: proc "contextless" (buf: []Node, used_nodes, reserved_bytes: int, committed_bytes := 0) -> []Node {
	_ = committed_bytes
	used := min(used_nodes, len(buf))
	if raw_data(buf) == nil || reserved_bytes <= 0 || used <= 0 {
		return nil
	}
	return buf[:used]
}

nodes_unmap :: proc "contextless" (nodes: []Node) {
	_ = nodes
}
