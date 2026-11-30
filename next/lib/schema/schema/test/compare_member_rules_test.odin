// `compare` over descriptions whose members carry rules of their own, as a model describes its tagged fields.
package schema_test

import "core:testing"
import "stury:lib/schema/rules"
import "stury:lib/schema/schema"
import "stury:testkit"

// An object with one member `a` whose node takes `kinds`, `node_rules` on the node and `member_rules` on the member.
@(private = "file")
member_description :: proc(kinds: rules.Kinds, node_rules, member_rules: rules.Rules) -> rules.Description {
	d: rules.Description
	d.allocator = context.allocator
	append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = 0})
	append(&d.nodes, rules.Node{kinds = kinds, array = -1, object = -1, rules = node_rules})
	members := make([]rules.Member, 1)
	members[0] = {name = "a", node = 1, rules = member_rules}
	append(&d.objects, rules.Object{members = members, additional = rules.NONE, keys = rules.NONE})
	return d
}

@(test)
compare_folds_member_rules_into_their_nodes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	on_member := member_description({.Integer}, {}, {minimum = "0"})
	defer rules.description_destroy(&on_member)
	on_node := member_description({.Integer}, {minimum = "0"}, {})
	defer rules.description_destroy(&on_node)

	cmp, err := schema.compare(&on_member, &on_node)
	defer schema.comparison_destroy(&cmp)
	testing.expect_value(t, err, nil)
	testing.expectf(t, cmp.old_in_new.verdict == .Yes, "old in new: %v %q", cmp.old_in_new.verdict, cmp.old_in_new.reason)
	testing.expectf(t, cmp.new_in_old.verdict == .Yes, "new in old: %v %q", cmp.new_in_old.verdict, cmp.new_in_old.reason)
}

@(test)
compare_names_a_member_whose_rules_clash_with_its_node :: proc(t: ^testing.T) {
	testkit.deadline(t)
	plain := member_description({.String}, {}, {})
	defer rules.description_destroy(&plain)
	clashing := member_description({.String}, {pattern = "^a"}, {pattern = "^b"})
	defer rules.description_destroy(&clashing)

	cmp, err := schema.compare(&plain, &clashing)
	defer schema.comparison_destroy(&cmp)
	testing.expect_value(t, err, nil)
	testing.expectf(t, cmp.old_in_new.verdict != .Yes, "the clashing member's rules were dropped")
	if cmp.old_in_new.verdict == .Unknown { testing.expect_value(t, cmp.old_in_new.reason, "a") }
}
