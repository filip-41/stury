package cli

import "base:runtime"
import "core:fmt"
import "core:strings"

// Single source of truth for subcommand -> completion scope routing across bash, zsh, and fish.
@(private = "file")
Scope_Route :: struct {
	scope:     Comp_Scope,
	subcmd:    string, // bash/zsh case pattern ("check", "fmt", ...) or schema verb ("infer", ...)
	is_verb:   bool,   // true for `schema <verb>`
	zsh_fn:    string,
	fish_cond: string,
}

@(private = "file", rodata)
SCOPE_ROUTES := [?]Scope_Route{
	{.Check,       "check",   false, "_stury_check",         "__fish_seen_subcommand_from check; and not __fish_seen_subcommand_from help"},
	{.Fmt,         "fmt",     false, "_stury_fmt",           "__fish_seen_subcommand_from fmt; and not __fish_seen_subcommand_from help"},
	{.Edit,        "edit",    false, "_stury_edit",          "__fish_seen_subcommand_from edit; and not __fish_seen_subcommand_from db help"},
	{.Diff,        "diff",    false, "_stury_diff",          "__fish_seen_subcommand_from diff; and not __fish_seen_subcommand_from schema help"},
	{.Merge,       "merge",   false, "_stury_merge",         "__fish_seen_subcommand_from merge; and not __fish_seen_subcommand_from help"},
	{.Inspect,     "inspect", false, "_stury_inspect",       "__fish_seen_subcommand_from inspect; and not __fish_seen_subcommand_from help"},
	{.Config,      "config",  false, "_stury_config",        "__fish_seen_subcommand_from config; and not __fish_seen_subcommand_from help"},
	{.Serve,       "serve",   false, "_stury_serve",         "__fish_seen_subcommand_from serve; and not __fish_seen_subcommand_from help"},
	{.Db,          "db",      false, "_stury_db",            "__fish_seen_subcommand_from db; and not __fish_seen_subcommand_from help"},
	{.Infer,       "infer",   true,  "_stury_schema_infer",  "__fish_seen_subcommand_from schema; and __fish_seen_subcommand_from infer; and not __fish_seen_subcommand_from help"},
	{.Sample,      "sample",  true,  "_stury_schema_sample", "__fish_seen_subcommand_from schema; and __fish_seen_subcommand_from sample; and not __fish_seen_subcommand_from help"},
	{.Odin,        "odin",    true,  "_stury_schema_odin",   "__fish_seen_subcommand_from schema; and __fish_seen_subcommand_from odin; and not __fish_seen_subcommand_from help"},
	{.Schema_Diff, "diff",    true,  "_stury_schema_diff",   "__fish_seen_subcommand_from schema; and __fish_seen_subcommand_from diff; and not __fish_seen_subcommand_from help"},
}

@(private = "file", rodata)
BASH_VAL_VARS := #partial [Comp_Val]string{
	.Format_In       = "from_formats",
	.Format_Out      = "to_formats",
	.Report          = "reports",
	.Compat          = "compats",
	.Xml_Arrays      = "xml_arrays",
	.Xml_Mixed       = "xml_mixed",
	.Yaml_Schema     = "yaml_schemas",
	.Out_Yaml_Schema = "out_yaml_schemas",
	.Dups            = "dups",
	.Schema_Draft    = "drafts",
	.Compress        = "compress_modes",
	.Decompress      = "decompress_modes",
	.Encoding        = "encodings",
	.Path_Out        = "path_outs",
	.Sq_Shadowing    = "sq_shadowings",
}

@(private = "file", optimization_mode = "favor_size")
comp_val_domain :: proc "contextless" (val: Comp_Val, dom: Comp_Domains) -> (label, words: string) {
	#partial switch val {
	case .Report:          return "report", dom.reports
	case .Compat:          return "compat", dom.compats
	case .Xml_Arrays:      return "mode", dom.xml_arrays
	case .Xml_Mixed:       return "mode", dom.xml_mixed
	case .Yaml_Schema:     return "dialect", dom.yaml_schemas
	case .Out_Yaml_Schema: return "dialect", dom.out_yaml_schemas
	case .Dups:            return "policy", dom.dups
	case .Schema_Draft:    return "draft", dom.drafts
	case .Compress:        return "codec", dom.compress
	case .Decompress:      return "codec", dom.decompress
	case .Encoding:        return "encoding", dom.encodings
	case .Path_Out:        return "dialect", dom.path_outs
	case .Sq_Shadowing:    return "mode", dom.sq_shadowings
	}
	return "", ""
}

@(private, optimization_mode = "favor_size")
write_completions_bash :: proc(osink: ^Out_Stream, dom: Comp_Domains, alloc: runtime.Allocator) -> bool {
	arity1_pat := flags_pattern_for_val(~bit_set[Comp_Val]{.None, .Pair_Any, .Pair_File}, true, alloc)
	defer delete(arity1_pat, alloc)
	arity2_pat := flags_pattern_for_val({.Pair_Any, .Pair_File}, false, alloc)
	defer delete(arity2_pat, alloc)
	dir_pat := flags_pattern_for_val({.Dir}, true, alloc)
	defer delete(dir_pat, alloc)
	file_pat := flags_pattern_for_val({.File}, true, alloc)
	defer delete(file_pat, alloc)
	pair_file_pat := flags_pattern_for_val({.Pair_File}, false, alloc)
	defer delete(pair_file_pat, alloc)
	pair_any_pat := flags_pattern_for_val({.Pair_Any}, false, alloc)
	defer delete(pair_any_pat, alloc)

	scope_w: [Comp_Scope]string
	for sc in Comp_Scope { scope_w[sc] = scope_flag_words(sc, alloc) }
	defer for sc in Comp_Scope { delete(scope_w[sc], alloc) }

	sb := strings.builder_make(0, 4096, alloc)
	defer strings.builder_destroy(&sb)

	strings.write_string(&sb, "# bash completion for stury (generated by `stury completions bash`)\n")
	strings.write_string(&sb, "_stury_completions() {\n")
	strings.write_string(&sb, "  local cur prev prev2 subcmd schema_verb db_action db_index_action opt val\n")
	strings.write_string(&sb, "  COMPREPLY=()\n")
	strings.write_string(&sb, "  cur=\"${COMP_WORDS[COMP_CWORD]}\"\n")
	strings.write_string(&sb, "  prev=\"\"\n  prev2=\"\"\n")
	strings.write_string(&sb, "  if [ \"$COMP_CWORD\" -gt 0 ]; then prev=\"${COMP_WORDS[COMP_CWORD-1]}\"; fi\n")
	strings.write_string(&sb, "  if [ \"$COMP_CWORD\" -gt 1 ]; then prev2=\"${COMP_WORDS[COMP_CWORD-2]}\"; fi\n\n")

	fmt.sbprintf(&sb, "  local from_formats=\"%s\"\n", dom.from_fmts)
	fmt.sbprintf(&sb, "  local to_formats=\"%s\"\n", dom.to_fmts)
	for val in Comp_Val {
		v := BASH_VAL_VARS[val]
		if v == "" || val == .Format_In || val == .Format_Out { continue }
		_, words := comp_val_domain(val, dom)
		fmt.sbprintf(&sb, "  local %s=\"%s\"\n", v, words)
	}
	fmt.sbprintf(&sb, "  local shells=\"%s\"\n", dom.shells)
	fmt.sbprintf(&sb, "  local subcommands=\"%s\"\n", dom.subcmds)
	fmt.sbprintf(&sb, "  local helptopics=\"%s\"\n", dom.help_topics)
	fmt.sbprintf(&sb, "  local schema_verbs=\"%s\"\n", dom.sverbs)
	fmt.sbprintf(&sb, "  local db_actions=\"%s\"\n", dom.db_actions)
	fmt.sbprintf(&sb, "  local db_index_actions=\"%s\"\n\n", dom.db_index_actions)

	// Detect subcommand while skipping option arguments (only the first non-option word can be a subcommand).
	strings.write_string(&sb, "  subcmd=\"\"\n  schema_verb=\"\"\n  db_action=\"\"\n  db_index_action=\"\"\n  local seen_pos=0\n  local i=1\n")
	strings.write_string(&sb, "  while [ \"$i\" -lt \"$COMP_CWORD\" ]; do\n")
	strings.write_string(&sb, "    local w=\"${COMP_WORDS[i]}\"\n")
	strings.write_string(&sb, "    case \"$w\" in\n")
	strings.write_string(&sb, "      --) break ;;\n")
	fmt.sbprintf(&sb, "      %s) i=$((i + 3)); continue ;;\n", arity2_pat)
	fmt.sbprintf(&sb, "      %s) i=$((i + 2)); continue ;;\n", arity1_pat)
	strings.write_string(&sb, "      -*) i=$((i + 1)); continue ;;\n")
	strings.write_string(&sb, "    esac\n")
	strings.write_string(&sb, "    if [ \"$seen_pos\" -eq 0 ]; then\n")
	strings.write_string(&sb, "      seen_pos=1\n")
	fmt.sbprintf(&sb, "      case \"$w\" in\n        %s) subcmd=\"$w\" ;;\n      esac\n", dom.subcmds_pat)
	strings.write_string(&sb, "    elif [ \"$subcmd\" = \"schema\" ] && [ -z \"$schema_verb\" ]; then\n")
	fmt.sbprintf(&sb, "      case \"$w\" in\n        %s) schema_verb=\"$w\" ;;\n      esac\n", dom.sverbs_pat)
	strings.write_string(&sb, "    elif [ \"$subcmd\" = \"db\" ] && [ -z \"$db_action\" ]; then\n")
	fmt.sbprintf(&sb, "      case \"$w\" in\n        %s) db_action=\"$w\" ;;\n      esac\n", dom.db_actions_pat)
	strings.write_string(&sb, "    elif [ \"$subcmd\" = \"db\" ] && [ \"$db_action\" = \"index\" ] && [ -z \"$db_index_action\" ]; then\n")
	fmt.sbprintf(&sb, "      case \"$w\" in\n        %s) db_index_action=\"$w\" ;;\n      esac\n", dom.db_index_actions_pat)
	strings.write_string(&sb, "    fi\n")
	strings.write_string(&sb, "    i=$((i + 1))\n")
	strings.write_string(&sb, "  done\n\n")

	// Arity-2 second argument (`--rawfile NAME FILE`, `--slurpfile NAME FILE`).
	strings.write_string(&sb, "  case \"$prev2\" in\n")
	fmt.sbprintf(&sb, "    %s) COMPREPLY=( $(compgen -f -- \"$cur\") ); return 0 ;;\n", pair_file_pat)
	strings.write_string(&sb, "  esac\n\n")

	// Handle `--flag=value`.
	strings.write_string(&sb, "  if [[ \"$cur\" == --*=* ]]; then\n")
	strings.write_string(&sb, "    opt=\"${cur%%=*}\"\n    val=\"${cur#*=}\"\n    local choices=\"\"\n")
	strings.write_string(&sb, "    case \"$opt\" in\n")
	for f in COMP_FLAGS {
		if v := BASH_VAL_VARS[f.val]; v != "" && f.long != "" {
			fmt.sbprintf(&sb, "      --%s) choices=\"$%s\" ;;\n", f.long, v)
		}
	}
	fmt.sbprintf(&sb, "      %s) COMPREPLY=( $(compgen -d -P \"${{opt}}=\" -- \"$val\") ); return 0 ;;\n", dir_pat)
	fmt.sbprintf(&sb, "      %s) COMPREPLY=( $(compgen -f -P \"${{opt}}=\" -- \"$val\") ); return 0 ;;\n", file_pat)
	strings.write_string(&sb, "    esac\n")
	strings.write_string(&sb, "    if [ -n \"$choices\" ]; then\n")
	strings.write_string(&sb, "      COMPREPLY=( $(compgen -W \"$choices\" -P \"${opt}=\" -- \"$val\") )\n")
	strings.write_string(&sb, "      declare -F __ltrim_colon_completions >/dev/null && __ltrim_colon_completions \"$cur\"\n")
	strings.write_string(&sb, "      return 0\n    fi\n  fi\n\n")

	// Handle `--flag value`.
	strings.write_string(&sb, "  case \"$prev\" in\n")
	for f in COMP_FLAGS {
		v := BASH_VAL_VARS[f.val]
		if v == "" || f.long == "" { continue }
		if f.val == .Format_In || f.val == .Format_Out {
			fmt.sbprintf(&sb, "    --%s) COMPREPLY=( $(compgen -W \"$%s\" -- \"$cur\") ); declare -F __ltrim_colon_completions >/dev/null && __ltrim_colon_completions \"$cur\"; return 0 ;;\n", f.long, v)
		} else {
			fmt.sbprintf(&sb, "    --%s) COMPREPLY=( $(compgen -W \"$%s\" -- \"$cur\") ); return 0 ;;\n", f.long, v)
		}
	}
	fmt.sbprintf(&sb, "    %s|%s) return 0 ;;\n", pair_any_pat, pair_file_pat)
	fmt.sbprintf(&sb, "    %s) COMPREPLY=( $(compgen -d -- \"$cur\") ); return 0 ;;\n", dir_pat)
	fmt.sbprintf(&sb, "    %s) COMPREPLY=( $(compgen -f -- \"$cur\") ); return 0 ;;\n", file_pat)
	strings.write_string(&sb, "  esac\n\n")

	strings.write_string(&sb, "  if [ \"$subcmd\" = \"completions\" ]; then\n")
	strings.write_string(&sb, "    if [[ \"$cur\" == -* ]]; then COMPREPLY=( $(compgen -W \"-h --help\" -- \"$cur\") )\n")
	strings.write_string(&sb, "    elif [ \"$prev\" = \"completions\" ]; then COMPREPLY=( $(compgen -W \"$shells\" -- \"$cur\") )\n")
	strings.write_string(&sb, "    fi; return 0\n  fi\n\n")

	strings.write_string(&sb, "  if [ \"$subcmd\" = \"help\" ]; then\n")
	strings.write_string(&sb, "    if [[ \"$cur\" == -* ]]; then COMPREPLY=( $(compgen -W \"-h --help\" -- \"$cur\") )\n")
	strings.write_string(&sb, "    elif [ \"$prev\" = \"help\" ]; then COMPREPLY=( $(compgen -W \"$helptopics\" -- \"$cur\") )\n")
	strings.write_string(&sb, "    elif [ \"$prev\" = \"schema\" ]; then COMPREPLY=( $(compgen -W \"$schema_verbs\" -- \"$cur\") )\n")
	strings.write_string(&sb, "    elif [ \"$prev\" = \"db\" ]; then COMPREPLY=( $(compgen -W \"index\" -- \"$cur\") )\n")
	strings.write_string(&sb, "    fi; return 0\n  fi\n\n")

	strings.write_string(&sb, "  if [ \"$subcmd\" = \"schema\" ] && [ -z \"$schema_verb\" ]; then\n")
	strings.write_string(&sb, "    if [[ \"$cur\" == -* ]]; then COMPREPLY=( $(compgen -W \"-h --help\" -- \"$cur\") )\n")
	strings.write_string(&sb, "    else COMPREPLY=( $(compgen -W \"$schema_verbs\" -- \"$cur\") ); fi; return 0\n  fi\n\n")

	strings.write_string(&sb, "  if [ \"$subcmd\" = \"db\" ] && [ -z \"$db_action\" ]; then\n")
	strings.write_string(&sb, "    if [[ \"$cur\" == -* ]]; then COMPREPLY=( $(compgen -W \"-h --help\" -- \"$cur\") )\n")
	strings.write_string(&sb, "    else COMPREPLY=( $(compgen -W \"$db_actions\" -- \"$cur\") ); fi; return 0\n  fi\n\n")

	strings.write_string(&sb, "  if [ \"$subcmd\" = \"db\" ] && [ \"$db_action\" = \"index\" ] && [ -z \"$db_index_action\" ]; then\n")
	strings.write_string(&sb, "    if [[ \"$cur\" == -* ]]; then COMPREPLY=( $(compgen -W \"-h --help\" -- \"$cur\") )\n")
	strings.write_string(&sb, "    else COMPREPLY=( $(compgen -W \"$db_index_actions\" -- \"$cur\") ); fi; return 0\n  fi\n\n")

	strings.write_string(&sb, "  if [ -z \"$subcmd\" ] && [ \"$seen_pos\" -eq 0 ] && [[ \"$cur\" != -* ]]; then\n")
	strings.write_string(&sb, "    COMPREPLY=( $(compgen -W \"$subcommands\" -- \"$cur\") ); return 0\n  fi\n\n")

	strings.write_string(&sb, "  if [[ \"$cur\" == -* ]]; then\n    local opts=\"\"\n    case \"$subcmd\" in\n")
	for r in SCOPE_ROUTES {
		if !r.is_verb { fmt.sbprintf(&sb, "      %s) opts=\"%s\" ;;\n", r.subcmd, scope_w[r.scope]) }
	}
	strings.write_string(&sb, "      schema)\n        case \"$schema_verb\" in\n")
	for r in SCOPE_ROUTES {
		if r.is_verb { fmt.sbprintf(&sb, "          %s) opts=\"%s\" ;;\n", r.subcmd, scope_w[r.scope]) }
	}
	strings.write_string(&sb, "        esac ;;\n")
	fmt.sbprintf(&sb, "      *) opts=\"%s\" ;;\n", scope_w[.Root])
	strings.write_string(&sb, "    esac\n    COMPREPLY=( $(compgen -W \"$opts\" -- \"$cur\") ); return 0\n  fi\n\n")
	strings.write_string(&sb, "  COMPREPLY=( $(compgen -f -- \"$cur\") )\n}\n")
	strings.write_string(&sb, "complete -o default -F _stury_completions stury\n")
	return out_stream_write(osink, transmute([]u8)strings.to_string(sb))
}

@(private = "file", optimization_mode = "favor_size")
write_zsh_val_suffix :: proc(sb: ^strings.Builder, val: Comp_Val, dom: Comp_Domains) {
	if label, words := comp_val_domain(val, dom); label != "" {
		fmt.sbprintf(sb, ":%s:(%s)", label, words)
		return
	}
	#partial switch val {
	case .Any:        strings.write_string(sb, ":value:")
	case .File:       strings.write_string(sb, ":file:_files")
	case .Dir:        strings.write_string(sb, ":directory:_directories")
	case .Format_In:  strings.write_string(sb, ":format:_stury_from_formats")
	case .Format_Out: strings.write_string(sb, ":format:_stury_to_formats")
	case .Pair_Any:   strings.write_string(sb, ":name: :value:")
	case .Pair_File:  strings.write_string(sb, ":name: :file:_files")
	}
}

@(private = "file", optimization_mode = "favor_size")
write_zsh_sq_escaped :: proc(sb: ^strings.Builder, s: string) {
	for b in transmute([]u8)s {
		if b == '\'' {
			strings.write_string(sb, "'\\''")
		} else {
			strings.write_byte(sb, b)
		}
	}
}

@(private = "file", optimization_mode = "favor_size")
write_zsh_scope_specs :: proc(sb: ^strings.Builder, scope: Comp_Scope, dom: Comp_Domains) {
	emit_spec :: proc(sb: ^strings.Builder, star, prefix, name, eq: string, f: Comp_Flag, dom: Comp_Domains) {
		fmt.sbprintf(sb, "    '%s%s%s%s[", star, prefix, name, eq)
		write_zsh_sq_escaped(sb, f.desc)
		strings.write_byte(sb, ']')
		write_zsh_val_suffix(sb, f.val, dom)
		strings.write_string(sb, "' \\\n")
	}
	for f in COMP_FLAGS {
		if scope not_in f.scopes || f.hidden { continue }
		star := "*" if f.repeatable else ""
		eq := "=" if (f.val != .None && f.val != .Pair_Any && f.val != .Pair_File) else ""
		if f.long != ""  { emit_spec(sb, star, "--", f.long, eq, f, dom) }
		if f.short != "" { emit_spec(sb, star, "-", f.short, "", f, dom) }
	}
}

@(private, optimization_mode = "favor_size")
write_completions_zsh :: proc(osink: ^Out_Stream, dom: Comp_Domains, alloc: runtime.Allocator) -> bool {
	sb := strings.builder_make(0, 8192, alloc)
	defer strings.builder_destroy(&sb)

	strings.write_string(&sb, "#compdef stury\n")
	strings.write_string(&sb, "# zsh completion for stury (generated by `stury completions zsh`)\n\n")

	// Dedicated format helpers using `compadd -a` so colon-bearing format names (`cbor:preferred`,
	// `yaml:merge`, `html:fragment`, `msgpack:compact`) never collide with `_arguments` `:` syntax.
	fmt.sbprintf(&sb, "_stury_from_formats() {{\n  local -a fmts=(%s)\n  compadd -a fmts\n}}\n\n", dom.from_fmts)
	fmt.sbprintf(&sb, "_stury_to_formats() {{\n  local -a fmts=(%s)\n  compadd -a fmts\n}}\n\n", dom.to_fmts)

	for r in SCOPE_ROUTES {
		if r.scope == .Db { continue }
		fmt.sbprintf(&sb, "%s() {{\n  _arguments -s \\\n", r.zsh_fn)
		write_zsh_scope_specs(&sb, r.scope, dom)
		strings.write_string(&sb, "    '*:file:_files'\n}\n\n")
	}

	emit_cmds :: proc(sb: ^strings.Builder, cmds: []Comp_Cmd) {
		for c in cmds {
			fmt.sbprintf(sb, "    '%s:", c.name)
			write_zsh_sq_escaped(sb, c.desc)
			strings.write_string(sb, "'\n")
		}
	}

	strings.write_string(&sb, "_stury_db_opts() {\n  _arguments -s \\\n")
	write_zsh_scope_specs(&sb, .Db, dom)
	strings.write_string(&sb, "    '*:file:_files'\n}\n\n")

	strings.write_string(&sb, "_stury_db_index() {\n  local -a idx_actions\n  idx_actions=(\n")
	emit_cmds(&sb, COMP_DB_INDEX_ACTIONS[:])
	strings.write_string(&sb, "  )\n  _arguments -s -C \\\n    '(-h --help)'{-h,--help}'[Show help]' \\\n    '1:index action:->iaction' \\\n    '*::arg:->iargs'\n")
	strings.write_string(&sb, "  case \"$state\" in\n    iaction) _describe -t db-index-actions 'db index action' idx_actions ;;\n    iargs) _stury_db_opts ;;\n  esac\n}\n\n")

	strings.write_string(&sb, "_stury_db() {\n  local -a actions\n  actions=(\n")
	emit_cmds(&sb, COMP_DB_ACTIONS[:])
	strings.write_string(&sb, "  )\n  _arguments -s -C \\\n    '(-h --help)'{-h,--help}'[Show help]' \\\n    '1:action:->action' \\\n    '*::arg:->args'\n")
	strings.write_string(&sb, "  case \"$state\" in\n    action) _describe -t db-actions 'db action' actions ;;\n    args)\n      case \"$line[1]\" in\n        index) _stury_db_index ;;\n        *) _stury_db_opts ;;\n      esac ;;\n  esac\n}\n\n")

	strings.write_string(&sb, "_stury_schema() {\n  local -a verbs\n  verbs=(\n")
	emit_cmds(&sb, COMP_SCHEMA_VERBS[:])
	strings.write_string(&sb, "  )\n  _arguments -s -C \\\n    '(-h --help)'{-h,--help}'[Show help]' \\\n    '1:subcommand:->verb' \\\n    '*::arg:->args'\n")
	strings.write_string(&sb, "  case \"$state\" in\n    verb) _describe -t schema-verbs 'schema subcommand' verbs ;;\n    args)\n      case \"$line[1]\" in\n")
	for r in SCOPE_ROUTES {
		if r.is_verb { fmt.sbprintf(&sb, "        %s) %s ;;\n", r.subcmd, r.zsh_fn) }
	}
	strings.write_string(&sb, "      esac ;;\n  esac\n}\n\n")

	strings.write_string(&sb, "_stury() {\n  local -a subcmds\n  subcmds=(\n")
	emit_cmds(&sb, COMP_SUBCOMMANDS[:])
	strings.write_string(&sb, "  )\n  _arguments -s -C \\\n")
	write_zsh_scope_specs(&sb, .Root, dom)
	strings.write_string(&sb, "    '1:subcommand or filter:->cmd' \\\n    '*::arg:->args'\n")
	strings.write_string(&sb, "  case \"$state\" in\n    cmd) _describe -t subcommands 'stury subcommand' subcmds ;;\n    args)\n      case \"$line[1]\" in\n")
	for r in SCOPE_ROUTES {
		if !r.is_verb { fmt.sbprintf(&sb, "        %s) %s ;;\n", r.subcmd, r.zsh_fn) }
	}
	strings.write_string(&sb, "        schema) _stury_schema ;;\n")
	fmt.sbprintf(&sb, "        completions) _arguments -s '(-h --help)'{{-h,--help}}'[Show help]' '1:shell:(%s)' ;;\n", dom.shells)
	fmt.sbprintf(&sb, "        help) _arguments -s -C '(-h --help)'{{-h,--help}}'[Show help]' '1:subcommand:(%s)' '*::arg:->hargs'; [[ \"$state\" == \"hargs\" && \"$line[1]\" == \"schema\" ]] && _values 'schema verb' %s; [[ \"$state\" == \"hargs\" && \"$line[1]\" == \"db\" ]] && _values 'db topic' index ;;\n", dom.help_topics, dom.sverbs)
	strings.write_string(&sb, "        *) _files ;;\n      esac ;;\n  esac\n}\n\n")
	strings.write_string(&sb, "if [[ \"$funcstack[1]\" == \"_stury\" ]]; then\n  _stury \"$@\"\nelse\n  compdef _stury stury\nfi\n")
	return out_stream_write(osink, transmute([]u8)strings.to_string(sb))
}

@(private = "file", optimization_mode = "favor_size")
write_fish_sq_escaped :: proc(sb: ^strings.Builder, s: string) {
	for b in transmute([]u8)s {
		switch b {
		case '\'': strings.write_string(sb, "\\'")
		case '\\': strings.write_string(sb, "\\\\")
		case:      strings.write_byte(sb, b)
		}
	}
}

@(private = "file", optimization_mode = "favor_size")
write_fish_scope_flags :: proc(sb: ^strings.Builder, cond: string, scope: Comp_Scope, dom: Comp_Domains) {
	for f in COMP_FLAGS {
		if scope not_in f.scopes || f.hidden { continue }
		strings.write_string(sb, "complete -c stury -n '")
		strings.write_string(sb, cond)
		strings.write_byte(sb, '\'')
		if f.short != "" { fmt.sbprintf(sb, " -s %s", f.short) }
		if f.long != "" { fmt.sbprintf(sb, " -l %s", f.long) }
		if label, words := comp_val_domain(f.val, dom); label != "" {
			fmt.sbprintf(sb, " -x -a '%s'", words)
		} else {
			#partial switch f.val {
			case .Any, .Pair_Any, .Pair_File: strings.write_string(sb, " -r")
			case .File:                       strings.write_string(sb, " -r -F")
			case .Dir:                        strings.write_string(sb, " -x -a '(__fish_complete_directories)'")
			case .Format_In:                  fmt.sbprintf(sb, " -x -a '%s'", dom.from_fmts)
			case .Format_Out:                 fmt.sbprintf(sb, " -x -a '%s'", dom.to_fmts)
			}
		}
		strings.write_string(sb, " -d '")
		write_fish_sq_escaped(sb, f.desc)
		strings.write_string(sb, "'\n")
	}
}

@(private, optimization_mode = "favor_size")
write_completions_fish :: proc(osink: ^Out_Stream, dom: Comp_Domains, alloc: runtime.Allocator) -> bool {
	sb := strings.builder_make(0, 8192, alloc)
	defer strings.builder_destroy(&sb)

	root_cond := strings.concatenate({"not __fish_seen_subcommand_from ", dom.subcmds}, alloc)
	defer delete(root_cond, alloc)

	strings.write_string(&sb, "# fish completion for stury (generated by `stury completions fish`)\n")
	for sc in COMP_SUBCOMMANDS {
		fmt.sbprintf(&sb, "complete -c stury -n '__fish_use_subcommand' -f -a '%s' -d '", sc.name)
		write_fish_sq_escaped(&sb, sc.desc)
		strings.write_string(&sb, "'\n")
	}
	strings.write_byte(&sb, '\n')
	for sv in COMP_SCHEMA_VERBS {
		fmt.sbprintf(&sb, "complete -c stury -n '__fish_seen_subcommand_from schema; and not __fish_seen_subcommand_from %s' -f -a '%s' -d '", dom.sverbs, sv.name)
		write_fish_sq_escaped(&sb, sv.desc)
		strings.write_string(&sb, "'\n")
	}
	strings.write_byte(&sb, '\n')
	for da in COMP_DB_ACTIONS {
		fmt.sbprintf(&sb, "complete -c stury -n '__fish_seen_subcommand_from db; and not __fish_seen_subcommand_from help; and not __fish_seen_subcommand_from %s' -f -a '%s' -d '", dom.db_actions, da.name)
		write_fish_sq_escaped(&sb, da.desc)
		strings.write_string(&sb, "'\n")
	}
	strings.write_byte(&sb, '\n')
	for ia in COMP_DB_INDEX_ACTIONS {
		fmt.sbprintf(&sb, "complete -c stury -n '__fish_seen_subcommand_from db; and __fish_seen_subcommand_from index; and not __fish_seen_subcommand_from help; and not __fish_seen_subcommand_from %s' -f -a '%s' -d '", dom.db_index_actions, ia.name)
		write_fish_sq_escaped(&sb, ia.desc)
		strings.write_string(&sb, "'\n")
	}
	strings.write_byte(&sb, '\n')
	fmt.sbprintf(&sb, "complete -c stury -n '__fish_seen_subcommand_from completions; and not __fish_seen_subcommand_from %s' -f -a '%s' -d 'Target shell'\n", dom.shells, dom.shells)
	strings.write_string(&sb, "complete -c stury -n '__fish_seen_subcommand_from completions' -s h -l help -d 'Show help'\n")
	fmt.sbprintf(&sb, "complete -c stury -n '__fish_seen_subcommand_from help; and not __fish_seen_subcommand_from %s' -f -a '%s' -d 'Help topic'\n", dom.help_topics, dom.help_topics)
	fmt.sbprintf(&sb, "complete -c stury -n '__fish_seen_subcommand_from help; and __fish_seen_subcommand_from schema; and not __fish_seen_subcommand_from %s' -f -a '%s' -d 'Schema subcommand'\n", dom.sverbs, dom.sverbs)
	strings.write_string(&sb, "complete -c stury -n '__fish_seen_subcommand_from help; and __fish_seen_subcommand_from db; and not __fish_seen_subcommand_from index' -f -a 'index' -d 'Store index subcommand'\n")
	strings.write_string(&sb, "complete -c stury -n '__fish_seen_subcommand_from help' -s h -l help -d 'Show help'\n\n")

	// Inline literal subcommand lists directly in `-n '...'` (avoiding `set -l` scoping bugs in fish).
	write_fish_scope_flags(&sb, root_cond, .Root, dom)
	for r in SCOPE_ROUTES {
		write_fish_scope_flags(&sb, r.fish_cond, r.scope, dom)
	}

	return out_stream_write(osink, transmute([]u8)strings.to_string(sb))
}
