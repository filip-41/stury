package engine

import "stury:formats/html"

// Re-exports of `html.Rewriter` streaming HTML rewrite API so `capi/` can wrap it without
// importing format packages directly (`TOP_EDGES["capi"] = {"stury", "engine"}`).

Html_Rewriter :: html.Rewriter
Html_Rewriter_Options :: html.Rewriter_Options
Html_Rewriter_Error :: html.Rewriter_Error
Html_Rewriter_Element :: html.Rewriter_Element
Html_Rewriter_Text :: html.Rewriter_Text
Html_Rewriter_End_Tag :: html.Rewriter_End_Tag

html_rewriter_new :: html.rewriter_new
html_rewriter_free :: html.rewriter_free
html_rewriter_on_element :: html.rewriter_on_element
html_rewriter_on_text :: html.rewriter_on_text
html_rewriter_write :: html.rewriter_write
html_rewriter_end :: html.rewriter_end

html_element_tag_name :: html.element_tag_name
html_element_set_tag_name :: html.element_set_tag_name
html_element_has_attr :: html.element_has_attr
html_element_get_attr :: html.element_get_attr
html_element_set_attr :: html.element_set_attr
html_element_remove_attr :: html.element_remove_attr
html_element_before :: html.element_before
html_element_after :: html.element_after
html_element_prepend :: html.element_prepend
html_element_append :: html.element_append
html_element_set_inner :: html.element_set_inner
html_element_replace :: html.element_replace
html_element_remove :: html.element_remove
html_element_remove_and_keep_content :: html.element_remove_and_keep_content
html_element_on_end_tag :: html.element_on_end_tag

html_text_bytes :: html.text_bytes
html_text_is_last :: html.text_is_last
html_text_before :: html.text_before
html_text_after :: html.text_after
html_text_replace :: html.text_replace
html_text_remove :: html.text_remove

html_end_tag_name :: html.end_tag_name
html_end_tag_before :: html.end_tag_before
html_end_tag_after :: html.end_tag_after
html_end_tag_remove :: html.end_tag_remove
