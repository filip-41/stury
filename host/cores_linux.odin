#+build linux
package host

import "core:os"

@(private = "file")
read_small_file :: proc(path: string, buf: []u8) -> (string, bool) {
	f, err := os.open(path)
	if err != nil {
		return "", false
	}
	defer os.close(f)
	total := 0
	for total < len(buf) {
		n, rerr := os.read(f, buf[total:])
		if n > 0 {
			total += n
		}
		if rerr != nil || n == 0 {
			break
		}
	}
	return string(buf[:total]), total > 0
}

@(private = "file")
is_safe_cgroup_subpath :: proc "contextless" (sub: string) -> bool {
	if len(sub) == 0 || sub[0] != '/' {
		return false
	}
	i := 0
	for i < len(sub) {
		if sub[i] == 0 {
			return false
		}
		if sub[i] == '/' {
			i += 1
			continue
		}
		start := i
		for i < len(sub) && sub[i] != '/' {
			if sub[i] == 0 {
				return false
			}
			i += 1
		}
		if sub[start:i] == ".." {
			return false
		}
	}
	return true
}

@(private = "file")
join_cgroup_path :: proc "contextless" (buf: []u8, root, sub, file: string) -> (string, bool) {
	s := sub
	for len(s) > 0 && s[len(s) - 1] == '/' {
		s = s[:len(s) - 1]
	}
	need := len(root) + len(s) + len(file)
	if need > len(buf) {
		return "", false
	}
	off := copy(buf, root)
	off += copy(buf[off:], s)
	off += copy(buf[off:], file)
	return string(buf[:off]), true
}

@(private = "file")
parent_subpath :: proc "contextless" (sub: string) -> (string, bool) {
	s := sub
	for len(s) > 0 && s[len(s) - 1] == '/' {
		s = s[:len(s) - 1]
	}
	if len(s) == 0 {
		return "", false
	}
	for i := len(s) - 1; i >= 0; i -= 1 {
		if s[i] == '/' {
			return s[:i], true
		}
	}
	return "", true
}

@(private = "file")
cgroup_v2_cores :: proc(v2_path: string) -> (cores: int, ok: bool) {
	best := 0
	found := false
	sub := v2_path if is_safe_cgroup_subpath(v2_path) else ""
	for {
		path_buf: [512]u8
		if path, pok := join_cgroup_path(path_buf[:], "/sys/fs/cgroup", sub, "/cpu.max"); pok {
			data_buf: [128]u8
			if raw, rok := read_small_file(path, data_buf[:]); rok {
				if c, cok := parse_cgroup_v2_cpu_max(raw); cok {
					best = c if !found else min(best, c)
					found = true
				}
			}
		}
		next_sub, has_parent := parent_subpath(sub)
		if !has_parent {
			break
		}
		sub = next_sub
	}
	return best, found
}

@(private = "file")
cgroup_v1_cores_at :: proc(root, v1_path: string) -> (cores: int, ok: bool) {
	best := 0
	found := false
	sub := v1_path if is_safe_cgroup_subpath(v1_path) else ""
	for {
		qpath_buf: [512]u8
		ppath_buf: [512]u8
		qpath, qpok := join_cgroup_path(qpath_buf[:], root, sub, "/cpu.cfs_quota_us")
		ppath, ppok := join_cgroup_path(ppath_buf[:], root, sub, "/cpu.cfs_period_us")
		if qpok && ppok {
			q_buf: [128]u8
			p_buf: [128]u8
			qraw, qrok := read_small_file(qpath, q_buf[:])
			praw, prok := read_small_file(ppath, p_buf[:])
			if qrok && prok {
				if c, cok := parse_cgroup_v1_quota(qraw, praw); cok {
					best = c if !found else min(best, c)
					found = true
				}
			}
		}
		next_sub, has_parent := parent_subpath(sub)
		if !has_parent {
			break
		}
		sub = next_sub
	}
	return best, found
}

// Returns the number of CPU cores available to this process, clamped by any Linux cgroup v2 or v1 CPU quota (always >= 1).
effective_core_count :: proc() -> int {
	host_cores := max(os.get_processor_core_count(), 1)
	cgroup_buf: [4096]u8
	v2_path, v1_cpu_path := "", ""
	if raw, ok := read_small_file("/proc/self/cgroup", cgroup_buf[:]); ok {
		v2_path, v1_cpu_path = parse_proc_cgroup_paths(raw)
	}
	if quota_cores, ok := cgroup_v2_cores(v2_path); ok {
		return max(min(host_cores, quota_cores), 1)
	}
	if quota_cores, ok := cgroup_v1_cores_at("/sys/fs/cgroup/cpu", v1_cpu_path); ok {
		return max(min(host_cores, quota_cores), 1)
	}
	if quota_cores, ok := cgroup_v1_cores_at("/sys/fs/cgroup/cpu,cpuacct", v1_cpu_path); ok {
		return max(min(host_cores, quota_cores), 1)
	}
	return host_cores
}
