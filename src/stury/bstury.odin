package stury

import "stury:engine"

// `.bstury` canonical binary container facade.
//
// A `.bstury` file stores one or more `tape.Document` values losslessly in a self-contained binary
// container. Loaded documents use `bstury.as()` (`SPEC_FORMATS[.Bstury]`) and work directly with `write`, `find`, `diff`,
// `edit`, `check`, and all query frontends without needing the origin parser.

BSTURY         :: engine.Bstury_Spec.Bstury
Bstury_Framing :: engine.Bstury_Framing

save_bstury           :: engine.bstury_save_document
save_bstury_documents :: engine.bstury_save_documents
peek_bstury           :: engine.bstury_peek
load_bstury           :: engine.bstury_load_document
load_bstury_at        :: engine.bstury_load_document_at
load_bstury_all       :: engine.bstury_load_documents
destroy_bstury        :: engine.bstury_destroy
