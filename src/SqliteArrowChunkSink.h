#ifndef RSQLITE_SQLITEARROWCHUNKSINK_H
#define RSQLITE_SQLITEARROWCHUNKSINK_H

#include <cstdint>
#include <string>
#include <vector>

#include "sqlite3-cpp.h"
#include "DbArrow.h"
#include "SqliteArrowColumn.h"
#include "SqliteArrowKind.h"
#include "SqliteRowSink.h"

// Row sink that collects up to `n_max` rows of `stmt`, all of them if negative,
// into an Arrow struct array with one child array per column.
// With `with_alt_types`, as for dbConnect(extended_types = TRUE),
// the declared types of dates and times decide the type of their columns.
// `integers` says how the first chunk types a column of integers,
// see SqliteArrowColumn::settle_integers().
//
// The first chunk of an execution types the columns by their values,
// and the later chunks keep these types, see SqliteArrowColumn.h.
// The values that the types change are counted, see append_coercions().
// A chunk that the sink builds fixes the types in `kinds`, kept by the result,
// unless an earlier chunk of the execution did: `kinds` is empty until then.
// The first chunk takes the types in `requested` instead of deciding them,
// unless it is NULL, see SqliteResultImpl::check_arrow_request():
// they are fixed only once the chunk is built,
// so that a request after a failed fetch can ask for other types.
// The chunk ends before a row whose text or blobs would take the data of a
// utf8 or binary column beyond `max_bytes`, see takes_row():
// the 2^31 - 1 bytes that the 32-bit offsets of these arrays can address,
// unless a test lowers them, see result_set_arrow_max_bytes().
// Columns of large_utf8 and large_binary have no such limit.
// A value that a column can't read, such as one that runs out of memory,
// fails the chunk with an error that names the column,
// which ends the execution like any error of a fetch.
//
// An SQLite error that ends the fetch carries no rows:
// finish(true) returns NULL and builds no array,
// so the rows read before the error are lost.
class SqliteArrowChunkSink : public SqliteRowSink {
  sqlite3_stmt* stmt;
  const int64_t n_max;
  const bool with_alt_types;
  const ARROW_INTEGERS integers;
  const int64_t max_bytes;
  int64_t n;
  std::vector<ArrowColumnType>& kinds;
  const std::vector<ArrowColumnType>* requested;
  std::vector<SqliteArrowColumn> columns;
  nanoarrow::UniqueArray out_array;
  nanoarrow::UniqueSchema out_schema;

public:
  SqliteArrowChunkSink(
    sqlite3_stmt* stmt_,
    int64_t n_max_,
    bool with_alt_types_,
    ARROW_INTEGERS integers_,
    int64_t max_bytes_,
    std::vector<ArrowColumnType>& kinds_,
    const std::vector<ArrowColumnType>* requested_ = NULL
  );

  // SqliteRowSink
  void begin(
    const std::vector<std::string>& names,
    const std::vector<DATA_TYPE>& types
  );
  // False for a row that would take a utf8 or binary column beyond
  // `max_bytes`: the next chunk starts with it.
  // Text or a blob beyond them on its own fails the chunk that it starts,
  // after the rows before it have come out in the chunks before,
  // also in a column that the first chunk fixed as the null type.
  bool takes_row();
  void append();
  int64_t remaining() const;
  // Builds the struct array and its schema, unless `failed`
  cpp11::sexp finish(bool failed);

  // Moves the struct array and its schema built by finish() to the caller
  void move_to(struct ArrowArray* array, struct ArrowSchema* schema);
  // Appends the values of the chunk that the types changed,
  // by column and kind, after finish()
  void append_coercions(std::vector<ArrowCoercion>& out) const;
};

#endif  // RSQLITE_SQLITEARROWCHUNKSINK_H
