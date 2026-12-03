// Pure parsers for Linux cgroup v1/v2 CPU quota files, kept platform-independent so unit tests cover them on all hosts.
package host

@(private = "file")
is_ascii_space :: proc "contextless" (c: u8) -> bool {
	return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\v' || c == '\f'
}

@(private = "file")
trim_ascii_space :: proc "contextless" (s: string) -> string {
	lo := 0
	for lo < len(s) && is_ascii_space(s[lo]) {
		lo += 1
	}
	hi := len(s)
	for hi > lo && is_ascii_space(s[hi - 1]) {
		hi -= 1
	}
	return s[lo:hi]
}

@(private = "file")
index_byte :: proc "contextless" (s: string, b: u8) -> int {
	for i in 0 ..< len(s) {
		if s[i] == b {
			return i
		}
	}
	return -1
}

@(private = "file")
parse_i64 :: proc "contextless" (s: string) -> (val: i64, ok: bool) {
	if len(s) == 0 {
		return 0, false
	}
	neg := false
	i := 0
	if s[0] == '-' {
		neg = true
		i = 1
	} else if s[0] == '+' {
		i = 1
	}
	if i >= len(s) {
		return 0, false
	}
	limit := u64(max(i64)) + (1 if neg else 0)
	acc: u64 = 0
	for ; i < len(s); i += 1 {
		c := s[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		d := u64(c - '0')
		if acc > (limit - d) / 10 {
			return 0, false
		}
		acc = acc * 10 + d
	}
	if neg {
		if acc == u64(max(i64)) + 1 {
			return min(i64), true
		}
		return -i64(acc), true
	}
	return i64(acc), true
}

@(private = "file")
quota_to_cores :: proc "contextless" (quota, period: i64) -> int {
	// Ceiling division `(quota + period - 1) / period` without overflow for positive `quota`, `period`.
	q := (quota - 1) / period + 1
	if q > i64(max(int)) {
		return max(int)
	}
	return max(int(q), 1)
}

@(private = "file")
has_controller :: proc "contextless" (controllers, target: string) -> bool {
	rest := controllers
	for len(rest) > 0 {
		comma := index_byte(rest, ',')
		tok: string
		if comma < 0 {
			tok = rest
			rest = ""
		} else {
			tok = rest[:comma]
			rest = rest[comma + 1:]
		}
		if tok == target {
			return true
		}
	}
	return false
}

// Parses a Linux cgroup v2 `cpu.max` file (`"<quota> <period>"`, or `"max <period>"`).
// Returns `(cores, true)` for a finite positive quota rounded up to whole cores (at least 1), or `(0, false)` when
// unlimited (`"max"`) or malformed.
parse_cgroup_v2_cpu_max :: proc "contextless" (data: string) -> (cores: int, ok: bool) {
	s := trim_ascii_space(data)
	if len(s) == 0 {
		return 0, false
	}
	i := 0
	for i < len(s) && !is_ascii_space(s[i]) {
		i += 1
	}
	quota_str := s[:i]
	if quota_str == "max" {
		return 0, false
	}
	quota, qok := parse_i64(quota_str)
	if !qok || quota <= 0 {
		return 0, false
	}
	for i < len(s) && is_ascii_space(s[i]) {
		i += 1
	}
	if i >= len(s) {
		return 0, false
	}
	j := i
	for j < len(s) && !is_ascii_space(s[j]) {
		j += 1
	}
	if j != len(s) {
		return 0, false
	}
	period, pok := parse_i64(s[i:j])
	if !pok || period <= 0 {
		return 0, false
	}
	return quota_to_cores(quota, period), true
}

// Parses Linux cgroup v1 `cpu.cfs_quota_us` and `cpu.cfs_period_us` file contents.
// Returns `(cores, true)` for positive quota & period rounded up to whole cores (at least 1), or `(0, false)` when
// unlimited (`<= 0`) or malformed.
parse_cgroup_v1_quota :: proc "contextless" (quota_data, period_data: string) -> (cores: int, ok: bool) {
	quota, qok := parse_i64(trim_ascii_space(quota_data))
	if !qok || quota <= 0 {
		return 0, false
	}
	period, pok := parse_i64(trim_ascii_space(period_data))
	if !pok || period <= 0 {
		return 0, false
	}
	return quota_to_cores(quota, period), true
}

// Extracts the cgroup v2 unified path (`0::<path>`) and cgroup v1 `cpu` controller path (`<id>:...cpu...:<path>`) from
// `/proc/self/cgroup` content. Missing entries are returned as empty strings.
parse_proc_cgroup_paths :: proc "contextless" (data: string) -> (v2_path: string, v1_cpu_path: string) {
	rest := data
	for len(rest) > 0 {
		nl := index_byte(rest, '\n')
		line: string
		if nl < 0 {
			line = rest
			rest = ""
		} else {
			line = rest[:nl]
			rest = rest[nl + 1:]
		}
		if len(line) > 0 && line[len(line) - 1] == '\r' {
			line = line[:len(line) - 1]
		}
		if len(line) == 0 {
			continue
		}
		c1 := index_byte(line, ':')
		if c1 < 0 {
			continue
		}
		after1 := line[c1 + 1:]
		c2 := index_byte(after1, ':')
		if c2 < 0 {
			continue
		}
		id := line[:c1]
		controllers := after1[:c2]
		path := after1[c2 + 1:]
		if len(path) == 0 {
			continue
		}
		if id == "0" && len(controllers) == 0 {
			if len(v2_path) == 0 {
				v2_path = path
			}
			continue
		}
		if len(v1_cpu_path) == 0 && has_controller(controllers, "cpu") {
			v1_cpu_path = path
		}
	}
	return v2_path, v1_cpu_path
}
