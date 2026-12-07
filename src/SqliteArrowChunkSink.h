#ifndef RSQLITE_SQLITEARROWCHUNKSINK_H
#define RSQLITE_SQLITEARROWCHUNKSINK_H

#include <string>
#include <vector>

#include "sqlite3-cpp.h"
#include "DbArrow.h"
#include "SqliteRowSink.h"

// Row sink that collects up to `n_max` rows of `stmt`, all of them if negative,
// into an Arrow struct array with one child array per column.
//
// SQLite is dynamically typed, so the chunk types each column by its values:
// int64 once a value is an integer, the null type while all values are NULL,
// also in a chunk of no rows.
// Each chunk types its columns on its own.
// A real, text or blob value is not supported yet:
// it fails the chunk with an error that names the column,
// which ends the execution like any error of a fetch.
//
// An SQLite error that ends the fetch carries no rows:
// finish(true) returns NULL and builds no array,
// so the rows read before the error are lost.
class SqliteArrowChunkSink : public SqliteRowSink {
  // The child array of a column, built once it holds an integer,
  // and its name
  struct Column {
    std::string name;
    bool is_int64;
    nanoarrow::UniqueArray array;
  };

  sqlite3_stmt* stmt;
  const int64_t n_max;
  int64_t n;
  std::vector<Column> columns;
  nanoarrow::UniqueArray out_array;
  nanoarrow::UniqueSchema out_schema;

public:
  SqliteArrowChunkSink(sqlite3_stmt* stmt_, int64_t n_max_);

  // SqliteRowSink
  void begin(
    const std::vector<std::string>& names,
    const std::vector<DATA_TYPE>& types
  );
  void append();
  int64_t remaining() const;
  // Builds the struct array and its schema, unless `failed`
  cpp11::sexp finish(bool failed);

  // Moves the struct array and its schema built by finish() to the caller
  void move_to(struct ArrowArray* array, struct ArrowSchema* schema);

private:
  void start_int64(Column& column);
  [[noreturn]] void stop_unsupported(
    const Column& column,
    int column_type
  ) const;
};

#endif  // RSQLITE_SQLITEARROWCHUNKSINK_H
