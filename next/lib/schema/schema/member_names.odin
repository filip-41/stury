// The members of an object block by name, where one name may have several members.
package schema

import "base:runtime"
import "stury:lib/schema/rules"

// The positions of an object block's members by name: `first` of a name, then `next` of a position, in member order.
@(private)
Member_Names :: struct {
	first: map[string]int,
	next:  [dynamic]int,
}

@(private, require_results)
member_names :: proc(members: []rules.Member, allocator: runtime.Allocator) -> (m: Member_Names) {
	m.first = make(map[string]int, len(members), allocator)
	next, err := make([dynamic]int, len(members), allocator)
	if err != nil { delete(m.first); return {} }
	m.next = next
	for i := len(members) - 1; i >= 0; i -= 1 {
		name := members[i].name
		prev, has := m.first[name]
		m.next[i] = prev if has else -1
		m.first[name] = i
	}
	return
}

@(private, require_results)
first_named :: proc "contextless" (m: ^Member_Names, name: string) -> int {
	return m.first[name] or_else -1
}

@(private, require_results)
next_named :: proc "contextless" (m: ^Member_Names, k: int) -> int {
	return m.next[k] if k >= 0 && k < len(m.next) else -1
}
