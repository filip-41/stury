package stury

import "stury:engine"

// 3-way syntax- and schema-aware merge facade over any registered format.

Merge_Strategy      :: engine.Merge_Strategy
Merge_Conflict_Kind :: engine.Merge_Conflict_Kind
Merge_Conflict      :: engine.Merge_Conflict
Merge_Options       :: engine.Merge_Options
Merge_Outcome       :: engine.Merge_Outcome
Merge_Result        :: engine.Merge_Result

merge :: proc {
	engine.merge_bytes,
	engine.merge_documents,
}

destroy_merge :: engine.merge_result_destroy
