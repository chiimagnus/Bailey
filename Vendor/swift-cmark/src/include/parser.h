#ifndef CMARK_PARSER_H
#define CMARK_PARSER_H

#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>

#include "references.h"
#include "node.h"
#include "buffer.h"

#ifdef __cplusplus
extern "C" {
#endif

#define MAX_LINK_LABEL_LENGTH 1000

typedef struct {
  int offset;
  int virtual_spaces;
} cmark_inline_source_line;

struct cmark_parser {
  struct cmark_mem *mem;
  /* A hashtable of urls in the current document for cross-references */
  struct cmark_map *refmap;
  /* The root node of the parser, always a CMARK_NODE_DOCUMENT */
  struct cmark_node *root;
  /* The last open block after a line is fully processed */
  struct cmark_node *current;
  /* See the documentation for cmark_parser_get_line_number() in cmark.h */
  int line_number;
  // Physical byte offsets and expanded partial tabs of inline-bearing lines,
  // before prefixes and reference definitions are removed from their buffers.
  cmark_inline_source_line *inline_columns;
  size_t inline_columns_capacity;
  /* See the documentation for cmark_parser_get_offset() in cmark.h */
  bufsize_t offset;
  /* See the documentation for cmark_parser_get_column() in cmark.h */
  bufsize_t column;
  /* See the documentation for cmark_parser_get_first_nonspace() in cmark.h */
  bufsize_t first_nonspace;
  /* See the documentation for cmark_parser_get_first_nonspace_column() in cmark.h */
  bufsize_t first_nonspace_column;
  bufsize_t thematic_break_kill_pos;
  /* See the documentation for cmark_parser_get_indent() in cmark.h */
  int indent;
  /* See the documentation for cmark_parser_is_blank() in cmark.h */
  bool blank;
  /* See the documentation for cmark_parser_has_partially_consumed_tab() in cmark.h */
  bool partially_consumed_tab;
  /* Contains the currently processed line */
  cmark_strbuf curline;
  /* See the documentation for cmark_parser_get_last_line_length() in cmark.h */
  bufsize_t last_line_length;
  /* FIXME: not sure about the difference with curline */
  cmark_strbuf linebuf;
  /* Options set by the user, see the Options section in cmark.h */
  int options;
  bool last_buffer_ended_with_cr;
  size_t total_size;
  cmark_llist *syntax_extensions;
  cmark_llist *inline_syntax_extensions;
  cmark_ispunct_func backslash_ispunct;
  /* used when parsing inlines, can be populated by extensions if any are loaded */
  int8_t *skip_chars;
  int8_t *special_chars;
};

// Finalize the block tree and reference definitions without moving or
// discarding footnotes. The parser retains ownership until it is freed.
CMARK_GFM_EXPORT
void cmark_parser_finish_blocks(cmark_parser *parser);

// Parse inlines against a finalized document's reference table. The
// reference owner must outlive this synchronous call; its expansion budget
// is shared across projected slices. NULL uses the parser's own table.
CMARK_GFM_EXPORT
cmark_node *cmark_parser_finish_with_references(cmark_parser *parser,
                                               cmark_parser *reference_owner);

static inline int cmark_parser_inline_column(const cmark_parser *parser,
                                             int line, int fallback) {
  if (parser && line > 0 && (size_t)line < parser->inline_columns_capacity &&
      parser->inline_columns[line].offset != INT_MIN)
    return parser->inline_columns[line].offset - parser->inline_columns[line].virtual_spaces;
  return fallback;
}

#ifdef __cplusplus
}
#endif

#endif
