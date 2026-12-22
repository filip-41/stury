package engine

import "stury:formats/bstury"
import "stury:lib/core/tape"

// Engine facade glue for `.bstury` canonical binary containers.
// Format ops live in `stury:formats/bstury`; `stury:stury` re-exports through these aliases.

Bstury_Spec         :: bstury.Spec
Bstury_Framing      :: bstury.Framing
Bstury_Save_Options :: bstury.Save_Options
Bstury_Load_Options :: bstury.Load_Options
Bstury_Load_Limits  :: bstury.Load_Limits
Bstury_Loaded_Doc   :: bstury.Loaded_Document
Bstury_Error        :: bstury.Error

bstury_save_document      :: bstury.save_document
bstury_save_documents     :: bstury.save_documents
bstury_peek               :: bstury.peek
bstury_peek_doc_meta      :: bstury.peek_doc_meta
bstury_load_document      :: bstury.load_document
bstury_load_document_at   :: bstury.load_document_at
bstury_load_documents     :: bstury.load_documents
bstury_fetch_rows         :: bstury.fetch_rows
bstury_fetch_documents    :: bstury.fetch_documents
bstury_is_tabular_doc     :: bstury.is_tabular_doc
bstury_limits_from_budget :: bstury.limits_from_budget
bstury_destroy            :: bstury.destroy

bstury_write              :: bstury.write
bstury_write_to           :: bstury.write_to
bstury_write_documents    :: bstury.write_documents
bstury_write_documents_to :: bstury.write_documents_to
bstury_check              :: bstury.check
bstury_unmarshal          :: bstury.unmarshal
bstury_marshal            :: bstury.marshal
bstury_marshal_to         :: bstury.marshal_to
bstury_commit_any         :: bstury.commit

bstury_origin_entry :: proc(meta: bstury.Doc_Meta) -> (Format_Entry, bool) {
	if meta.origin_format_id == 0 {
		return {}, false
	}
	return entry_of_tape_id(meta.origin_format_id)
}

bstury_framing_of :: proc "contextless" (fr: Framing) -> bstury.Framing {
	switch fr {
	case .Single:       return .Single
	case .Lines:        return .Lines
	case .Seq:          return .Seq
	case .Elements:     return .Elements
	case .Members:      return .Members
	case .Concatenated: return .Concatenated
	}
	return .Single
}

#assert(int(bstury.Framing.Single) == int(Framing.Single))
#assert(int(bstury.Framing.Lines) == int(Framing.Lines))
#assert(int(bstury.Framing.Seq) == int(Framing.Seq))
#assert(int(bstury.Framing.Elements) == int(Framing.Elements))
#assert(int(bstury.Framing.Members) == int(Framing.Members))
#assert(int(bstury.Framing.Concatenated) == int(Framing.Concatenated))

@(require_results)
bstury_build_at :: proc(
	src: []u8,
	doc_idx: u32,
	ro := tape.Options{},
	allocator := context.allocator,
) -> (doc: tape.Document, err: tape.Error) {
	ld, lerr := bstury.load_document_at(src, doc_idx, {limits = bstury.limits_from_budget(ro.budget), hash_seed = ro.seed}, allocator)
	if lerr.kind != .None {
		return {}, bstury.tape_error_of(lerr)
	}
	return ld.document, nil
}
