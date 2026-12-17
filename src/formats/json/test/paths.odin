package json_tests

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:math/rand"
import "core:slice"
import "core:strings"
import "core:testing"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:testkit"

// A grammar a generated text follows, and whether its read tolerates what the grammar refuses.
Flavor :: struct {
	spec:     json.Spec,
	tolerant: bool,
}

FLAVORS := [?]Flavor{{.Json, false}, {.Json, true}, {.Jsonc, false}, {.Jsonc, true}, {.Json5, false}, {.Json5, true}}

flavor_options :: proc(f: Flavor) -> json.Options {
	return {tolerate = {.Invalid_Utf8, .Non_Finite, .Lone_Surrogate} if f.tolerant else {}}
}

// A text of the suites a spec reads, which the reads over it must agree on whether it builds.
Corpus_File :: struct {
	name: string,
	data: []u8,
	spec: json.Spec,
}

@(private)
JSON_TEST_SUITE := #load_directory("conformance/JSONTestSuite/test_parsing")

@(private)
JSON5_SUITE_DIRS := [?][]runtime.Load_Directory_File {
	#load_directory("conformance/json5-tests/arrays"),
	#load_directory("conformance/json5-tests/comments"),
	#load_directory("conformance/json5-tests/misc"),
	#load_directory("conformance/json5-tests/new-lines"),
	#load_directory("conformance/json5-tests/numbers"),
	#load_directory("conformance/json5-tests/objects"),
	#load_directory("conformance/json5-tests/strings"),
}

@(private)
JSON5_TODO_DIR := #load_directory("conformance/json5-tests/todo")

// The JSONTestSuite files as JSON, and the JSON5 suite's as JSON5 and as JSONC.
corpus_files :: proc() -> [dynamic]Corpus_File {
	files := make([dynamic]Corpus_File)
	for f in JSON_TEST_SUITE {
		append(&files, Corpus_File{f.name, f.data, .Json})
	}
	for dir in JSON5_SUITE_DIRS {
		for f in dir {
			append(&files, Corpus_File{f.name, f.data, .Json5}, Corpus_File{f.name, f.data, .Jsonc})
		}
	}
	return files
}

// Over random texts of every grammar, strict and tolerant, and the suites' files, a scan's answers match the
// paths' reference answers over the build, and a text the build refuses is refused alike by every read.
@(test)
scan_agrees_with_the_build :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	state: rand.Default_Random_State
	context.random_generator = testkit.seeded(t, &state, 0x5eed)
	scans, found, refused := 0, 0, 0
	agree :: proc(t: ^testing.T, src: []u8, f: Flavor, paths: int, name: string, scans, found, refused: ^int) {
		defer free_all(context.temp_allocator)
		opts := flavor_options(f)
		doc, err := json.build(src, f.spec, opts)
		defer tape.destroy(&doc)
		if err != nil {
			refused^ += 1
			testkit.reads_refuse(t, json.reads(f.spec), json.as(f.spec), src, opts, err, name)
			return
		}
		names := key_names_of(&doc)
		want := make([dynamic]testkit.Ref_Answer, context.temp_allocator)
		for _ in 0 ..< paths {
			steps := random_path(names)
			d, derr := tape.demand_of([][]tape.Step{steps}, allocator = context.temp_allocator)
			if !testing.expectf(t, derr == nil, "%s demand: %v", name, derr) {
				continue
			}
			for dups in ([]tape.Duplicates{.Last, .First, .Group}) {
				clear(&want)
				testkit.reference_answers(&doc, steps, dups, &want)
				for stop in ([]bool{false, true}) {
					scan_opts := opts
					scan_opts.dups = dups
					s, serr := json.scan(src, &d, f.spec, {stop_early = stop}, scan_opts, context.temp_allocator)
					scans^ += 1
					ok := serr == nil
					if ok {
						if len(want) == 0 {
							_, p, _ := tape.answer({doc = &s}, 0, 0)
							ok &&= p == .Missing
						} else {
							for w, k in want {
								ni, p, has := tape.answer({doc = &s}, 0, k)
								ok &&= has && p == w.outcome
								if ok && w.outcome == .Found {
									found^ += 1
									node := doc.nodes[w.node]
									got := s.nodes[ni]
									ok &&= got.lo == node.lo && got.kind == node.kind && (node.kind > .Plain || got.n == node.n && got.spelling == node.spelling)
								}
							}
							_, _, extra := tape.answer({doc = &s}, 0, len(want))
							ok &&= !extra
						}
					}
					testing.expectf(t, ok, "%s %v %q %v stop %v: err=%v, reference %v", name, f, src, steps, stop, serr, want[:])
				}
			}
		}
	}
	for f in FLAVORS {
		for _ in 0 ..< testkit.rounds(200) {
			src := random_text(f)
			if rand.int_max(5) == 0 {
				corrupt(src)
			}
			agree(t, src, f, 12, "generated", &scans, &found, &refused)
		}
	}
	files := corpus_files()
	defer delete(files)
	for file in files {
		agree(t, file.data, {file.spec, false}, 6, file.name, &scans, &found, &refused)
		agree(t, file.data, {file.spec, true}, 6, file.name, &scans, &found, &refused)
	}
	log.infof("scan agreement: %d scans, %d found, %d texts refused", scans, found, refused)
	testing.expectf(t, scans > 20000 && found > scans / 10 && refused > 50, "%d scans, %d found, %d refused", scans, found, refused)
}

// Replaces one byte of `src` or cuts it short, so that the text is often not one any grammar reads.
corrupt :: proc(src: []u8) {
	if len(src) == 0 {
		return
	}
	bytes := [?]u8{'}', ']', ',', '"', 'x', ':', '/', 0xff}
	src[rand.int_max(len(src))] = bytes[rand.int_max(len(bytes))]
}

// The distinct keys of `doc`, the first dozen, and two a text lacks.
@(private = "file")
key_names_of :: proc(doc: ^tape.Document) -> []string {
	names := make([dynamic]string, context.temp_allocator)
	append(&names, "zz", "")
	for node, i in doc.nodes {
		if node.role != .Key || len(names) == 14 {
			continue
		}
		buf := make([]u8, node.n * 3, context.temp_allocator)
		text, _ := tape.node_text(doc, tape.Node_Index(i), buf)
		if !slice.contains(names[:], text) {
			append(&names, strings.clone(text, context.temp_allocator))
		}
	}
	return names[:]
}

// A white space, a comment where the grammar allows one, or nothing.
@(private = "file")
random_gap :: proc(b: ^strings.Builder, f: Flavor) {
	switch rand.int_max(8 if f.spec != .Json else 3) {
	case 0:
		strings.write_byte(b, ' ')
	case 1:
		strings.write_byte(b, '\n')
	case 2:
	case 3, 4:
		strings.write_string(b, `/* c * ] } " ' */`)
	case:
		strings.write_string(b, "// c ] } \" '\n")
	}
}

@(private = "file")
random_string :: proc(b: ^strings.Builder, f: Flavor) {
	quote := u8('\'') if f.spec == .Json5 && rand.int_max(3) == 0 else '"'
	strings.write_byte(b, quote)
	switch rand.int_max(6 if f.tolerant else 4) {
	case 0:
		strings.write_string(b, "s")
	case 1:
		strings.write_string(b, "ab\\n\\u00e9")
	case 2:
		strings.write_string(b, "a longer string of text that passes thirty-two bytes, and past sixty-four of them too")
	case 3:
		strings.write_string(b, "é€\U0001f600")
	case 4:
		strings.write_string(b, "a\xffb\xe2\x82")
	case:
		strings.write_string(b, "\\ud800 \\udc00x")
	}
	strings.write_byte(b, quote)
}

@(private = "file")
random_number :: proc(b: ^strings.Builder, f: Flavor) {
	switch rand.int_max(8 if f.spec == .Json5 || f.tolerant else 4) {
	case 0, 1:
		fmt.sbprint(b, rand.int_max(100))
	case 2:
		fmt.sbprint(b, "-1.5e3")
	case 3:
		fmt.sbprint(b, rand.int_max(100000), rand.int_max(100), sep = ".")
	case 4:
		strings.write_string(b, "NaN")
	case 5:
		strings.write_string(b, "-Infinity")
	case 6:
		strings.write_string(b, "+.5" if f.spec == .Json5 else "Infinity")
	case:
		strings.write_string(b, "0x1F" if f.spec == .Json5 else "NaN")
	}
}

// A random text of the grammar `f` in the temporary allocator.
random_text :: proc(f: Flavor) -> []u8 {
	b := strings.builder_make(context.temp_allocator)
	random_value(&b, 0, f)
	return transmute([]u8)strings.to_string(b)
}

@(private = "file")
random_value :: proc(b: ^strings.Builder, depth: int, f: Flavor) {
	keys := [?]string{"a", "b", "c", "long_key_x", "a_key_of_more_than_sixteen_bytes", "é", "seven77", "exactly8", "sixteen_bytes_16"}
	r := rand.int_max(10 if depth < 5 else 5)
	switch r {
	case 0:
		strings.write_string(b, "null")
	case 1:
		random_number(b, f)
	case 2:
		random_string(b, f)
	case 3:
		strings.write_string(b, "true" if rand.int_max(2) == 0 else "false")
	case 4:
		strings.write_string(b, `"ab"`)
	case 5, 6:
		strings.write_byte(b, '[')
		count := rand.int_max(5 if rand.int_max(8) != 0 else 40)
		for i in 0 ..< count {
			if i > 0 {
				strings.write_byte(b, ',')
			}
			random_gap(b, f)
			random_value(b, depth + 1, f)
			random_gap(b, f)
		}
		if f.spec != .Json && count > 0 && rand.int_max(4) == 0 {
			strings.write_byte(b, ',')
		}
		strings.write_byte(b, ']')
	case:
		strings.write_byte(b, '{')
		count := rand.int_max(5 if rand.int_max(8) != 0 else 20)
		for i in 0 ..< count {
			if i > 0 {
				strings.write_byte(b, ',')
			}
			random_gap(b, f)
			key := keys[rand.int_max(len(keys))]
			// An escaped key reads as its plain spelling.
			switch {
			case key == "b" && rand.int_max(3) == 0:
				key = `b`
			case key == "é" && rand.int_max(3) == 0:
				key = `é`
			}
			if f.spec == .Json5 && rand.int_max(3) == 0 && !strings.contains(key, "\\") && key != "é" {
				strings.write_string(b, key)
			} else {
				fmt.sbprintf(b, `"%s"`, key)
			}
			random_gap(b, f)
			strings.write_byte(b, ':')
			random_gap(b, f)
			random_value(b, depth + 1, f)
			random_gap(b, f)
		}
		if f.spec != .Json && count > 0 && rand.int_max(4) == 0 {
			strings.write_byte(b, ',')
		}
		strings.write_byte(b, '}')
	}
}

@(private = "file")
random_path :: proc(names: []string) -> []tape.Step {
	steps := make([]tape.Step, rand.int_max(6), context.temp_allocator)
	for &s in steps {
		switch rand.int_max(8) {
		case 0, 1:
			s = tape.Name(names[rand.int_max(len(names))])
		case 2:
			s = tape.Index(rand.int_max(7) - 3)
		case 3:
			s = tape.All{}
		case 4:
			s = tape.All{i32(rand.int_max(3))}
		case 5:
			s = tape.Slice{i32(rand.int_max(5) - 2), nil, 0}
		case 6:
			s = tape.Slice{i32(rand.int_max(3)), i32(rand.int_max(5) - 2), i32(rand.int_max(2))}
		case:
			s = tape.Slice{i32(rand.int_max(5) - 4), i32(rand.int_max(5) - 3), 0}
		}
	}
	return steps
}
