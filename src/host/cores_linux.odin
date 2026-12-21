#+build linux
package host

import "core:io"
import "core:os"
import "core:strconv"
import "core:strings"

@(private = "file")
parse_positive_u64 :: proc(s: string) -> (u64, bool) {
	if len(s) == 0 || s[0] < '0' || s[0] > '9' || strings.index_byte(s, '_') >= 0 {
		return 0, false
	}
	v, ok := strconv.parse_u64_of_base(s, 10)
	return v, ok && v > 0
}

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
		total += max(n, 0)
		if rerr == io.Error.EOF || (rerr == nil && n == 0) {
			return string(buf[:total]), true
		}
		if rerr != nil {
			return "", false
		}
	}
	extra: [1]u8
	extra_n, extra_err := os.read(f, extra[:])
	if extra_n == 0 && (extra_err == io.Error.EOF || extra_err == nil) {
		return string(buf[:total]), true
	}
	return "", false
}

@(private = "file")
read_cpu_max_cores :: proc(path: string, host_cores: int) -> (int, bool) {
	buf: [128]u8
	text, ok := read_small_file(path, buf[:])
	if !ok {
		return 0, false
	}
	s := strings.trim_space(text)
	sep := strings.index_any(s, " \t\n\r\v\f")
	if sep < 0 {
		return 0, false
	}
	quota, qok := parse_positive_u64(s[:sep])
	period, pok := parse_positive_u64(strings.trim_left_space(s[sep:]))
	if !qok || !pok {
		return 0, false
	}
	// Ceiling division `(quota + period - 1) / period` without overflow for positive `quota`, `period`.
	cores := (quota - 1) / period + 1
	return int(min(cores, u64(host_cores))), true
}

@(private = "file")
cgroup_v2_path :: proc(buf: []u8) -> (string, bool) {
	text, ok := read_small_file("/proc/self/cgroup", buf)
	if !ok {
		return "", false
	}
	for line in strings.split_lines_iterator(&text) {
		if strings.has_prefix(line, "0::") {
			p := strings.trim_right(strings.trim_space(line[3:]), "/")
			if len(p) > 0 && p[0] == '/' {
				return p, true
			}
			return "", false
		}
	}
	return "", false
}

// Returns the number of CPU cores available to this process, clamped by the minimum finite Linux cgroup v2 `cpu.max`
// quota along the process's `/proc/self/cgroup` directory hierarchy up to `/sys/fs/cgroup` (always >= 1).
effective_core_count :: proc() -> int {
	host_cores := max(os.get_processor_core_count(), 1)
	best := host_cores
	cg_buf: [4096]u8
	if v2_path, ok := cgroup_v2_path(cg_buf[:]); ok {
		PREFIX :: "/sys/fs/cgroup"
		SUFFIX :: "/cpu.max"
		path_buf: [4096]u8
		for dir := v2_path; len(dir) > 0; {
			if len(PREFIX) + len(dir) + len(SUFFIX) <= len(path_buf) {
				n := copy(path_buf[:], PREFIX)
				n += copy(path_buf[n:], dir)
				n += copy(path_buf[n:], SUFFIX)
				if cores, cok := read_cpu_max_cores(string(path_buf[:n]), host_cores); cok {
					best = min(best, cores)
				}
			}
			slash := strings.last_index_byte(dir, '/')
			if slash <= 0 {
				break
			}
			dir = dir[:slash]
		}
	}
	if cores, ok := read_cpu_max_cores("/sys/fs/cgroup/cpu.max", host_cores); ok {
		best = min(best, cores)
	}
	return max(best, 1)
}
