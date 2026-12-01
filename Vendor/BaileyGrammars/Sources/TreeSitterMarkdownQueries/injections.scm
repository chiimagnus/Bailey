(fenced_code_block
  (info_string
    (language) @injection.language)
  (code_fence_content) @injection.content
  (#set! injection.include-unnamed-children))

; Keep HTML punctuation, but not Markdown block-continuation prefixes.
((html_block) @injection.content
 (#set! injection.language "html")
 (#set! injection.include-unnamed-children))

(document . (section . (thematic_break) (_) @injection.content (thematic_break)) (#set! injection.language "yaml"))

([(minus_metadata) (plus_metadata)] @injection.content (#set! injection.language "yml"))

((inline) @injection.content (#set! injection.language "markdown_inline"))
