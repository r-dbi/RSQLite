#ifndef RSQLITE_SQLITEARROWCOLUMN_H
#define RSQLITE_SQLITEARROWCOLUMN_H

#include <cstdint>
#include <string>

#include "sqlite3-cpp.h"
#include "DbArrow.h"
#include "SqliteArrowKind.h"

// The child array of a result column in an Arrow chunk, and its type.
//
// SQLite is dynamically typed, so the first chunk of an execution types each
// column by its values: the first value that is not NULL decides,
// int64 for an integer and double for a real.
// An int64 column widens to double when a real arrives later in that chunk.
// A column whose values in that chunk are all NULL, also in a chunk of no rows,
// takes the type of its declared affinity, as dbFetch() does:
// int64 for INTEGER, double for REAL and NUMERIC, such as BOOLEAN,
// and the null type without a declared type, as for an expression.
//
// The later chunks of the execution keep these types,
// and convert the values that don't fit:
// an integer in a double column becomes the nearest double,
// exact up to 2^53 in magnitude;
// a real in an int64 column is truncated toward zero,
// and NULL beyond the range of int64, infinities included;
// any integer or real value in a column of the null type is NULL.
//
// These conversions are silent until the conversion reports (F4a) exist;
// the chunks are fetched only through unexported entry points until then.
// Two examples, pinned in tests/testthat/test-arrow-column-types.R:
// - A column declared FLOATING POINT has INTEGER affinity,
//   and keeps a real such as 3.9 that it can't store as an integer.
//   With the rows NULL and 3.9 fetched one chunk at a time,
//   the first chunk types the column int64 and the second gives 3.
// - An expression has no declared type:
//   in `SELECT CASE WHEN id > 1 THEN 2.5 END`,
//   a first chunk of only NULL values types the column as the null type,
//   and every later integer or real becomes NULL.
// TODO: Report the values that these conversions change,
// and the integers that change when an int64 column widens to double.
//
// Text and blob values are not supported yet: either fails the chunk,
// also in a column of the null type,
// as does a column of NULL values whose declared affinity is TEXT or BLOB.
class SqliteArrowColumn {
  sqlite3_stmt* stmt;
  int j;
  std::string name;

  ARROW_KIND kind;
  // Set when an earlier chunk of the execution fixed the kind
  bool fixed;
  // The array of the chunk, started once the kind is decided
  nanoarrow::UniqueArray array;
  // Rows of the chunk seen while undecided, all of them NULL
  int64_t pending_nulls;

public:
  // `fixed_kind` is the kind that an earlier chunk of the execution decided,
  // AK_UNDECIDED in its first chunk
  SqliteArrowColumn(
    sqlite3_stmt* stmt_,
    int j_,
    const std::string& name_,
    ARROW_KIND fixed_kind
  );

  ARROW_KIND get_kind() const;

  // Appends the value of the current row of the statement
  void append();
  // Completes the chunk:
  // a column that has seen only NULL takes its declared affinity
  void finish();
  void set_schema(struct ArrowSchema* schema) const;
  void move_to(struct ArrowArray* out);

private:
  ARROW_KIND kind_from_decltype() const;

  void start(ARROW_KIND kind_);
  void append_integer();
  void append_real();
  void append_null();
  void append_double(double value);
  void append_truncated(double value);
  void promote_to_double();
  [[noreturn]] void stop_unsupported(const char* type) const;
};

#endif  // RSQLITE_SQLITEARROWCOLUMN_H
