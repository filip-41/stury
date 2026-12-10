package xsd

import "base:intrinsics"
import "stury:lib/schema/rules"

// Ordered XML Content Models (64-state Glushkov NFA + O(N) Linear Sequence)

@(private = "file")
MAX_GLUSHKOV_STATES :: 64

@(private = "file")
Glushkov_Frag :: struct {
	first:    u64,
	last:     u64,
	nullable: bool,
}

@(private = "file")
Glushkov_Status :: enum u8 {
	Ok,
	Overflow,
	Unsupported_All,
	Failed,
}

@(private)
particle_has_order_constraint :: proc(p: ^Compiled_Particle, depth, max_depth: int) -> bool {
	if p == nil || p.max_occ == 0 || depth > max_depth { return false }
	switch p.kind {
	case .Elem, .All:
		return false
	case .Any:
		return p.wildcard.ns_rule != .Any || p.wildcard.process != .Skip
	case .Choice:
		if (p.max_occ > 1 && p.max_occ != UNBOUNDED) || p.min_occ > 1 { return true }
		for i in 0 ..< len(p.children) {
			if particle_has_order_constraint(&p.children[i], depth + 1, max_depth) { return true }
		}
		return false
	case .Seq:
		active := 0
		for i in 0 ..< len(p.children) {
			ch := &p.children[i]
			if ch.max_occ == 0 { continue }
			active += 1
			if active >= 2 { return true }
			if particle_has_order_constraint(ch, depth + 1, max_depth) { return true }
		}
		return false
	}
	return false
}

@(private = "file")
particle_has_active :: proc(p: ^Compiled_Particle, depth, max_depth: int) -> bool {
	if p == nil || p.max_occ == 0 || depth > max_depth { return false }
	switch p.kind {
	case .Elem, .Any:
		return true
	case .Seq, .Choice, .All:
		for i in 0 ..< len(p.children) {
			if particle_has_active(&p.children[i], depth + 1, max_depth) { return true }
		}
		return false
	}
	return false
}

@(private = "file")
glushkov_add_follow :: proc "contextless" (particles: []rules.Xml_Particle, from_mask, to_mask: u64) {
	if from_mask == 0 || to_mask == 0 { return }
	for m := from_mask; m != 0; m &= m - 1 {
		idx := intrinsics.count_trailing_zeros(m)
		particles[idx].follow_mask |= to_mask
	}
}

@(private = "file")
glushkov_concat :: proc "contextless" (particles: []rules.Xml_Particle, a, b: Glushkov_Frag) -> Glushkov_Frag {
	glushkov_add_follow(particles, a.last, b.first)
	return {
		first    = a.first | (b.first if a.nullable else 0),
		last     = b.last | (a.last if b.nullable else 0),
		nullable = a.nullable && b.nullable,
	}
}

@(private = "file")
glushkov_build_inner :: proc(
	b: ^Desc_Builder,
	p: ^Compiled_Particle,
	particles: ^[dynamic]rules.Xml_Particle,
	depth: int,
) -> (Glushkov_Frag, Glushkov_Status) {
	if !db_check_depth(b, depth) || !db_charge_step(b) { return {}, .Failed }
	switch p.kind {
	case .Elem:
		if len(particles^) >= MAX_GLUSHKOV_STATES { return {}, .Overflow }
		idx := len(particles^)
		kept := db_keep(b, p.name)
		if db_failed(b) || !db_push(b, particles, rules.Xml_Particle{name = kept}) { return {}, .Failed }
		bit := u64(1) << uint(idx)
		return {first = bit, last = bit, nullable = false}, .Ok

	case .Any:
		if len(particles^) >= MAX_GLUSHKOV_STATES { return {}, .Overflow }
		idx := len(particles^)
		wc := rules.Xml_Wildcard{ns_rule = p.wildcard.ns_rule, process = p.wildcard.process, ns_list = p.wildcard.ns_list}
		if !db_push(b, particles, rules.Xml_Particle{is_any = true, wildcard = wc}) { return {}, .Failed }
		bit := u64(1) << uint(idx)
		return {first = bit, last = bit, nullable = false}, .Ok

	case .Seq:
		if len(p.children) == 0 { return {nullable = true}, .Ok }
		acc := Glushkov_Frag{nullable = true}
		for i in 0 ..< len(p.children) {
			sub, st := glushkov_build_particle(b, &p.children[i], particles, depth + 1)
			if st != .Ok { return {}, st }
			acc = glushkov_concat(particles^[:], acc, sub)
		}
		return acc, .Ok

	case .Choice:
		if len(p.children) == 0 { return {nullable = true}, .Ok }
		acc: Glushkov_Frag
		for i in 0 ..< len(p.children) {
			sub, st := glushkov_build_particle(b, &p.children[i], particles, depth + 1)
			if st != .Ok { return {}, st }
			acc.first |= sub.first
			acc.last |= sub.last
			acc.nullable ||= sub.nullable
		}
		return acc, .Ok

	case .All:
		return {}, .Unsupported_All
	}
	return {nullable = true}, .Ok
}

@(private = "file")
glushkov_build_particle :: proc(
	b: ^Desc_Builder,
	p: ^Compiled_Particle,
	particles: ^[dynamic]rules.Xml_Particle,
	depth: int,
) -> (Glushkov_Frag, Glushkov_Status) {
	if !db_check_depth(b, depth) || !db_charge_step(b) { return {}, .Failed }
	if p.max_occ == 0 || !particle_has_active(p, 0, b.max_depth) {
		return {nullable = true}, .Ok
	}
	// Fast paths for common occurrences (`{1,1}`, `{0,1}`, `{1,inf}`, `{0,inf}`).
	if p.max_occ == 1 {
		f, st := glushkov_build_inner(b, p, particles, depth)
		if st != .Ok { return {}, st }
		if p.min_occ == 0 { f.nullable = true }
		return f, .Ok
	}
	if p.max_occ == UNBOUNDED {
		if p.min_occ <= 1 {
			f, st := glushkov_build_inner(b, p, particles, depth)
			if st != .Ok { return {}, st }
			glushkov_add_follow(particles^[:], f.last, f.first)
			if p.min_occ == 0 { f.nullable = true }
			return f, .Ok
		}
		if p.min_occ > MAX_GLUSHKOV_STATES { return {}, .Overflow }
		acc := Glushkov_Frag{nullable = true}
		for _ in 0 ..< p.min_occ - 1 {
			sub, st := glushkov_build_inner(b, p, particles, depth)
			if st != .Ok { return {}, st }
			acc = glushkov_concat(particles^[:], acc, sub)
		}
		tail, st := glushkov_build_inner(b, p, particles, depth)
		if st != .Ok { return {}, st }
		glushkov_add_follow(particles^[:], tail.last, tail.first)
		return glushkov_concat(particles^[:], acc, tail), .Ok
	}
	// Finite bounded repetition `E{min_occ, max_occ}`: `min_occ` required copies + nested optional suffix `(E (E ...)?)?`.
	if p.max_occ > MAX_GLUSHKOV_STATES { return {}, .Overflow }
	acc := Glushkov_Frag{nullable = true}
	for _ in 0 ..< p.min_occ {
		sub, st := glushkov_build_inner(b, p, particles, depth)
		if st != .Ok { return {}, st }
		acc = glushkov_concat(particles^[:], acc, sub)
	}
	opt_n := p.max_occ - p.min_occ
	if opt_n > 0 {
		opt_frags := make([dynamic]Glushkov_Frag, 0, int(opt_n), b.scratch)
		for _ in 0 ..< opt_n {
			sub, st := glushkov_build_inner(b, p, particles, depth)
			if st != .Ok { return {}, st }
			if !db_push(b, &opt_frags, sub) { return {}, .Failed }
		}
		suffix := opt_frags[len(opt_frags) - 1]
		suffix.nullable = true
		for i := len(opt_frags) - 2; i >= 0; i -= 1 {
			suffix = glushkov_concat(particles^[:], opt_frags[i], suffix)
			suffix.nullable = true
		}
		acc = glushkov_concat(particles^[:], acc, suffix)
	}
	return acc, .Ok
}

@(private = "file")
flatten_linear_seq :: proc(
	b: ^Desc_Builder,
	p: ^Compiled_Particle,
	slots: ^[dynamic]rules.Xml_Particle,
	seen: ^map[string]struct{},
	depth: int,
) -> bool {
	if depth > b.max_depth || db_failed(b) { return false }
	for i in 0 ..< len(p.children) {
		ch := &p.children[i]
		if ch.max_occ == 0 { continue }
		if ch.kind == .Seq && ch.min_occ == 1 && ch.max_occ == 1 {
			if !flatten_linear_seq(b, ch, slots, seen, depth + 1) { return false }
			continue
		}
		if ch.kind != .Elem { return false }
		if ch.min_occ >= u64(max(u32)) || (ch.max_occ != UNBOUNDED && ch.max_occ >= u64(max(u32))) { return false }
		_, _, just_inserted, merr := map_entry(seen, ch.name)
		if merr != nil { db_note_alloc_fail(b); return false }
		if !just_inserted { return false }
		kept := db_keep(b, ch.name)
		if db_failed(b) { return false }
		max_u := max(u32) if ch.max_occ == UNBOUNDED else u32(ch.max_occ)
		if !db_push(b, slots, rules.Xml_Particle{name = kept, min_occ = u32(ch.min_occ), max_occ = max_u}) {
			return false
		}
	}
	return true
}

@(private = "file")
finish_linear_cm :: proc(obj_idx: i32, root: ^Compiled_Particle, slots: []rules.Xml_Particle, mixed: bool) -> rules.Xml_Content_Model {
	last_req := i32(-1)
	for &sp, idx in slots {
		sp.prev_req = last_req
		if sp.min_occ > 0 { last_req = i32(idx) }
	}
	return {
		object    = obj_idx,
		particles = slots,
		last_req  = last_req,
		nullable  = root.min_occ == 0 || last_req < 0,
		mixed     = mixed,
		linear    = true,
	}
}

// O(N) linear sequence fallback for flat distinct-element sequences exceeding 64 Glushkov NFA states.
@(private = "file")
try_build_linear_sequence :: proc(
	b: ^Desc_Builder,
	root: ^Compiled_Particle,
	obj_idx: i32,
	mixed: bool,
	sum: ^Particle_Summary,
	interned_members: []rules.Member,
	min_slots: int,
) -> (cm: rules.Xml_Content_Model, ok: bool) {
	if root.kind != .Seq || root.min_occ > 1 || root.max_occ != 1 { return {}, false }

	// Fast path: flat top-level sequence whose children match `sum.members` 1:1 with `supply_count == 1`.
	// Reuses already-interned `interned_members[i].name` without hash maps or `db_keep` lookups.
	if sum != nil && len(root.children) >= min_slots && len(root.children) == len(sum.members) && len(interned_members) == len(sum.members) {
		flat_distinct := true
		for i in 0 ..< len(root.children) {
			ch := &root.children[i]
			if ch.kind != .Elem || ch.max_occ == 0 || sum.members[i].supply_count != 1 || ch.name != sum.members[i].name ||
				ch.min_occ >= u64(max(u32)) || (ch.max_occ != UNBOUNDED && ch.max_occ >= u64(max(u32))) {
				flat_distinct = false
				break
			}
		}
		if flat_distinct {
			slots, serr := make([]rules.Xml_Particle, len(root.children), b.scratch)
			if serr != nil { db_note_alloc_fail(b); return {}, false }
			for i in 0 ..< len(root.children) {
				ch := &root.children[i]
				max_u := max(u32) if ch.max_occ == UNBOUNDED else u32(ch.max_occ)
				slots[i] = {name = interned_members[i].name, min_occ = u32(ch.min_occ), max_occ = max_u}
			}
			return finish_linear_cm(obj_idx, root, slots, mixed), true
		}
	}

	slots := make([dynamic]rules.Xml_Particle, 0, len(root.children), b.scratch)
	seen := make(map[string]struct{}, max(len(root.children), 8), b.scratch)
	if !flatten_linear_seq(b, root, &slots, &seen, 0) || db_failed(b) || len(slots) < min_slots { return {}, false }
	return finish_linear_cm(obj_idx, root, slots[:], mixed), true
}

@(private)
db_record_content_model :: proc(
	b: ^Desc_Builder,
	obj_idx: i32,
	root: ^Compiled_Particle,
	mixed: bool,
	sum: ^Particle_Summary,
	interned_members: []rules.Member,
) {
	if db_failed(b) { return }
	// Wide flat distinct sequences (> 64 active elements) always overflow 64-state Glushkov; build directly in O(N).
	if root.kind == .Seq && root.min_occ <= 1 && root.max_occ == 1 && len(root.children) > MAX_GLUSHKOV_STATES {
		if lin_cm, lok := try_build_linear_sequence(b, root, obj_idx, mixed, sum, interned_members, MAX_GLUSHKOV_STATES + 1); lok {
			_ = db_push_cm(b, lin_cm)
			return
		}
		if db_failed(b) { return }
	}
	particles := make([dynamic]rules.Xml_Particle, 0, min(len(root.children) + 4, MAX_GLUSHKOV_STATES), b.scratch)
	frag, st := glushkov_build_particle(b, root, &particles, 0)
	switch st {
	case .Failed:
		return
	case .Ok:
		if len(particles) == 0 { return }
		cm := rules.Xml_Content_Model{
			object      = obj_idx,
			particles   = particles[:],
			first_mask  = frag.first,
			accept_mask = frag.last,
			nullable    = frag.nullable,
			mixed       = mixed,
		}
		_ = db_push_cm(b, cm)
	case .Overflow:
		if lin_cm, lok := try_build_linear_sequence(b, root, obj_idx, mixed, sum, interned_members, 2); lok {
			_ = db_push_cm(b, lin_cm)
			return
		}
		if !db_failed(b) {
			b.err = make_error(.Unsupported, "ordered XML content model exceeds 64 NFA states", b.err_alloc)
		}
	case .Unsupported_All:
		if !db_failed(b) {
			b.err = make_error(.Unsupported, "xs:all inside an ordered content model is not supported", b.err_alloc)
		}
	}
}
