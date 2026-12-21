package stury

import "stury:lib/core/bstury"

// `.bstury` canonical binary container facade.
//
// A `.bstury` file stores one or more `tape.Document` values losslessly in a self-contained binary
// container. Loaded documents use `bstury.as()` (`SPEC_FORMATS[.Bstury]`) and work directly with `write`, `find`, `diff`,
// `edit`, `check`, and all query frontends without needing the origin parser.

BSTURY         :: bstury.Spec.Bstury
Bstury_Framing :: bstury.Framing

save_bstury           :: bstury.save_document
save_bstury_documents :: bstury.save_documents
peek_bstury           :: bstury.peek
load_bstury           :: bstury.load_document
load_bstury_at        :: bstury.load_document_at
load_bstury_all       :: bstury.load_documents
destroy_bstury        :: bstury.destroy
