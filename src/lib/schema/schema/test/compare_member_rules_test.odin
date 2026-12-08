// `compare` over descriptions where object member rules live on dedicated child nodes (or `allOf` wrappers).
package schema_test

import "core:testing"
import "stury:lib/schema/rules"
import "stury:lib/schema/schema"
import "stury:testkit/util"

// An object with one member `a` whose node takes `kinds` and `node_rules`, optionally layered with `extra_rules` via `allOf`.
@(private = "file")
member_description :: proc(kinds: rules.Kinds, node_rules: rules.Rules, extra_rules: Maybe(rules.Rules) = nil) -> rules.Description {
	d: rules.Description
	d.allocator = context.allocator
	append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = 0})
	if er, has := extra_rules.?; has {
		all_of := make([]rules.Node_Index, 2)
		all_of[0], all_of[1] = 2, 3
		append(&d.nodes, rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1, all_of = all_of})
		append(&d.nodes, rules.Node{kinds = kinds, array = -1, object = -1, rules = node_rules})
		append(&d.nodes, rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1, rules = er})
	} else {
		append(&d.nodes, rules.Node{kinds = kinds, array = -1, object = -1, rules = node_rules})
	}
	members := make([]rules.Member, 1)
	members[0] = {name = "a", node = 1}
	append(&d.objects, rules.Object{members = members, additional = rules.NONE, keys = rules.NONE})
	return d
}

@(test)
compare_proves_layered_member_node_rules_equivalent :: proc(t: ^testing.T) {
	util.deadline(t)
	layered := member_description({.Integer}, {}, rules.Rules{minimum = "0"})
	defer rules.description_destroy(&layered)
	direct := member_description({.Integer}, {minimum = "0"})
	defer rules.description_destroy(&direct)

	cmp, err := schema.compare(&layered, &direct)
	defer schema.comparison_destroy(&cmp)
	testing.expect_value(t, err, nil)
	testing.expectf(t, cmp.old_in_new.verdict == .Yes, "old in new: %v %q", cmp.old_in_new.verdict, cmp.old_in_new.reason)
	testing.expectf(t, cmp.new_in_old.verdict == .Yes, "new in old: %v %q", cmp.new_in_old.verdict, cmp.new_in_old.reason)
}

@(test)
compare_rejects_narrowed_member_patterns :: proc(t: ^testing.T) {
	util.deadline(t)
	plain := member_description({.String}, {})
	defer rules.description_destroy(&plain)
	clashing := member_description({.String}, {pattern = "^a"}, rules.Rules{pattern = "^b"})
	defer rules.description_destroy(&clashing)

	cmp, err := schema.compare(&plain, &clashing)
	defer schema.comparison_destroy(&cmp)
	testing.expect_value(t, err, nil)
	testing.expectf(t, cmp.old_in_new.verdict != .Yes, "the layered member's patterns were dropped")
}
