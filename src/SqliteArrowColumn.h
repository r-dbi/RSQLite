#ifndef RSQLITE_SQLITEARROWCOLUMN_H
#define RSQLITE_SQLITEARROWCOLUMN_H

#include <cstdint>
#include <string>
#include <utility>
#include <vector>

#include "sqlite3-cpp.h"
#include "DbArrow.h"
#include "SqliteArrowCoercion.h"
#include "SqliteArrowKind.h"

// The child array of a result column in an Arrow chunk, and its type.
//
// SQLite is dynamically typed, so the first chunk of an execution types each
// column by its values: the first value that is not NULL decides,
// int64 for an integer, double for a real, utf8 for text and binary for a blob.
// An int64 column widens to double when a real arrives later in that chunk.
// A column whose values in that chunk are all NULL, also in a chunk of no rows,
// takes the type of its declared affinity, as dbFetch() does:
// int64 for INTEGER, double for REAL and NUMERIC, such as BOOLEAN,
// utf8 for TEXT, such as VARCHAR, binary for BLOB,
// and the null type without a declared type, as for an expression.
//
// Values of another storage class than the type of their column
// are read as SQLite converts them, in any chunk:
// - numbers in a utf8 or binary column are the text that SQLite renders,
//   as dbFetch() reads them;
// - text in a binary column is its bytes as UTF-8 text;
// - a blob in a utf8 column keeps its bytes, also in a UTF-16 database,
//   as dbFetch() reads it with dbConnect(check_utf8 = TRUE);
// - text and blobs in an int64 or double column are their leading integer
//   or leading real, as for CAST(), and NULL where SQLite would saturate
//   the leading integer in an int64 column.
//   Text and blobs in an int64 column that a real widens later in the first
//   chunk take the readings as reals that they would have in a double column,
//   so that the values don't depend on the order of the rows.
//
// A utf8 array holds only valid UTF-8 without NUL bytes, as R strings need.
// SQLite doesn't check text, so text or a blob in a utf8 column
// that isn't valid UTF-8 or holds a NUL byte is NULL,
// as dbFetch() reads it with dbConnect(check_utf8 = TRUE);
// a binary column keeps such bytes.
// A utf8 column checks this also on a connection with check_utf8 = FALSE,
// where dbFetch() keeps such bytes.
// In a UTF-16 database, SQLite converts text to UTF-8, and a lone surrogate
// at the end of the text gives bytes that aren't valid UTF-8.
//
// With `extended_types`, a column declared DATE, TIME, DATETIME or TIMESTAMP,
// which dbFetch() reads as Date, hms or POSIXct in UTC,
// is date32, time64[us] or timestamp[us, UTC] whatever its values.
// An expression has no declared type and follows its values, as for dbFetch().
// Values are read as dbFetch() reads them, see append_date() and append_time().
// Text that doesn't parse and blobs are NULL, where dbFetch() warns,
// and so are values that the Arrow type can't hold:
// a count of days beyond 32 bits, which dbFetch() wraps,
// a time outside the day, which dbFetch() keeps as a duration,
// and microseconds beyond int64.
//
// The later chunks of the execution keep the types of the first,
// and convert the values that don't fit:
// an integer in a double column becomes the nearest double,
// exact up to 2^53 in magnitude;
// a real in an int64 column is truncated toward zero,
// and NULL beyond the range of int64, infinities included;
// any value in a column of the null type is NULL.
//
// A fetch can request the types of all columns instead,
// see SqliteResultImpl::check_arrow_request():
// they are fixed from the first chunk on,
// as if an earlier chunk had decided them,
// whatever the values and the declared types.
// Besides the types that a first chunk decides,
// a fetch can request the integer types int8 to int64 and uint8 to uint64,
// bool, float, large_utf8, large_binary, date64,
// time32 in seconds or milliseconds, time64 in microseconds or nanoseconds,
// and timestamp and duration in any of these units,
// a timestamp with any time zone or none;
// other types fail before any row is read,
// see requested_arrow_kinds() in result.cpp:
// - an integer column takes integers as they are,
//   reals truncated toward zero as in an int64 column,
//   and text and blobs as their leading integer, as for CAST(),
//   read in full where SQLite would saturate it, so that uint64 takes 2^64 - 1;
//   a value beyond the range of the type is NULL,
//   a negative one in an unsigned column too;
// - bool takes the values of an integer column whose range is 0 to 1:
//   0 is false and 1 true, a real such as 0.5 or 1.5 is truncated,
//   and -1 or 2 are beyond the range, NULL;
//   text such as 'true' reads as 0, as for CAST(), and is false;
// - float takes the nearest float, as double takes the nearest double:
//   integers beyond 2^24 in magnitude that the float doesn't hold exactly
//   are counted as rounded, reals aren't, also those that become 0;
//   a real beyond the range of float is NULL, an infinity stays one;
// - large_utf8 and large_binary take the values of utf8 and binary,
//   without their byte limit, see below;
// - date64 takes the days of date32 in milliseconds,
//   and is NULL only beyond the range of int64 milliseconds;
// - time32, time64 and a timestamp in other units, a timestamp with another
//   time zone or none, and duration take the seconds that dbFetch() reads
//   from a TIME or a DATETIME column in their unit, see append_time():
//   the time zone is only the metadata of a timestamp,
//   whose value is the time since 1970-01-01 00:00:00 UTC also without one,
//   so that text such as '2020-01-01 12:00:00' is read as UTC,
//   and text with an offset is shifted to UTC, as SQLite's `datetime()` does;
//   a duration is the hms duration of dbFetch(), not limited to a day.
//   Seconds and milliseconds round the fraction of a real to their unit
//   and drop the digits of text beyond it, and count these values;
//   nanoseconds keep nine digits of text, and the nearest nanosecond
//   to the value that a real holds.
//
// The column counts the values that these rules change or make NULL,
// by kind, see SqliteArrowCoercion.h,
// and R warns once per column and kind after the chunk is complete,
// see R/warn-coercion.R:
// - values read as another storage class, such as text in an int64 column,
//   a number in a utf8 column, or a blob in a utf8 column;
// - integers in a double column that the double doesn't hold exactly,
//   also those of an int64 column that a real widens,
//   and in a float column that the float doesn't hold exactly;
// - reals with a fraction in an integer or bool column, truncated;
// - reals and text with a fraction that a time, timestamp or duration
//   in seconds or milliseconds rounds or drops, rounded or truncated;
// - every NULL that the rules give for a value that isn't NULL.
// Integers that a double holds, reals without a fraction in an int64 column,
// and numbers that a date or time column reads as days or seconds
// are not counted: they keep their value, or dbFetch() reads them alike.
// Two examples, pinned in tests/testthat/test-arrow-column-types.R:
// - A column declared FLOATING POINT has INTEGER affinity,
//   and keeps a real such as 3.9 that it can't store as an integer.
//   With the rows NULL and 3.9 fetched one chunk at a time,
//   the first chunk types the column int64 and the second gives 3.
// - An expression has no declared type:
//   in `SELECT CASE WHEN id > 1 THEN 2.5 END`,
//   a first chunk of only NULL values types the column as the null type,
//   and every later value becomes NULL.
//
// The bytes of a utf8 or binary column of a chunk must not exceed a limit,
// the 2^31 - 1 that the 32-bit offsets of these arrays can address:
// the chunk asks fits() before each row, see SqliteArrowChunkSink::takes_row().
// Text or a blob whose bytes alone exceed the limit always fails,
// valid UTF-8 or not, in a utf8 or binary column, an undecided one,
// or one of the null type, so that it never becomes NULL silently.
// The 64-bit offsets of large_utf8 and large_binary address any chunk,
// so these columns have no byte limit: the number of rows that the fetch
// asks for bounds the memory of their chunk, as it bounds that of a
// data-frame fetch, and SQLite's limit on the length of a value
// bounds each value.
// A chunk that the memory can't hold fails with an error.
//
// A value that SQLite can't convert for lack of memory fails the chunk at once,
// also on the last row of a chunk, whose error the next step would only keep.
// SQLite tells only by the error code of the connection
// that reading text or a blob as a real ran out of memory;
// an out-of-memory code that a call on the connection left since the previous
// fetch is cleared before the reading.
class SqliteArrowColumn {
  sqlite3_stmt* stmt;
  int j;
  std::string name;

  ARROW_KIND kind;
  // The unit of a time, timestamp or duration, and the time zone
  // of a timestamp, empty without one, see ArrowColumnType
  ARROW_UNIT unit;
  std::string timezone;
  // Set when an earlier chunk of the execution fixed the kind
  bool fixed;
  // How the first chunk types a column of integers, see settle_integers()
  ARROW_INTEGERS integers;
  // The array of the chunk, started once the kind is decided
  nanoarrow::UniqueArray array;
  // Rows of the chunk seen while undecided, all of them NULL
  int64_t pending_nulls;
  // Rows of the chunk whose text or blob an open int64 column has read
  // as an integer, with their reading as a real,
  // where it differs or where the integer isn't exact as a double,
  // for promote_to_double()
  std::vector<std::pair<int64_t, double> > text_reals;
  // The values of the chunk that the type changed
  CoercionLog coercions;
  // The text and blobs that an open int64 column has read as integers,
  // as converted or out of range, counted once the type is final:
  // as they are in finish(), all of them converted in promote_to_double()
  CoercionLog open_texts;
  // Those of a column that settle_integers() turned into the digits
  // of its integers, named with the int64 that they were read as
  CoercionLog digit_texts;
  // The bytes of the current value for a utf8 or binary column,
  // set when fits() has read them for append(), see read_bytes(),
  // and whether a utf8 column takes them rather than NULL
  bool bytes_read;
  struct ArrowBufferView bytes;
  bool bytes_valid;
  // The bytes of the current value that fits() has checked,
  // for the error of stop_too_long()
  int64_t value_size;

public:
  // `fixed_type` is the type that an earlier chunk of the execution decided,
  // or that the fetch requests, of the kind AK_UNDECIDED otherwise.
  // With `with_alt_types`, the declared type decides a date or time column.
  // `integers_` says how the first chunk types a column of integers,
  // see settle_integers().
  SqliteArrowColumn(
    sqlite3_stmt* stmt_,
    int j_,
    const std::string& name_,
    const ArrowColumnType& fixed_type,
    bool with_alt_types,
    ARROW_INTEGERS integers_ = AI_INT64
  );

  ArrowColumnType get_type() const;

  // Whether the data of a utf8 or binary column of the chunk can take
  // the bytes of the current value within `max_bytes`;
  // a column of the null type takes no text or blob beyond them on its own,
  // the other types take every value
  bool fits(int64_t max_bytes);
  // Fails for a value that fits() found beyond `max_bytes` on its own
  [[noreturn]] void stop_too_long(int64_t max_bytes) const;
  // Appends the value of the current row of the statement
  void append();
  // Completes the chunk:
  // a column that has seen only NULL takes its declared affinity
  void finish();
  void set_schema(struct ArrowSchema* schema) const;
  void move_to(struct ArrowArray* out);
  // Appends the values of the chunk that the type changed, after finish()
  void append_coercions(std::vector<ArrowCoercion>& out) const;

private:
  ARROW_KIND kind_from_decltype() const;
  ArrowColumnType temporal_type_from_decltype() const;

  void start(const ArrowColumnType& type_);
  void append_value(int column_type);
  void append_int64(int column_type);
  void read_bytes(int column_type, ARROW_KIND bytes_kind);
  void append_bytes(int column_type);
  void append_date(int column_type);
  void append_time(int column_type);
  void append_integer(int column_type);
  void append_float(int column_type);
  void append_null();
  void append_double(double value);
  bool leading_integer_fits(int64_t value) const;
  const char* value_text() const;
  double value_real(int column_type) const;
  void promote_to_double();
  void settle_integers();
  std::string type_name() const;
  [[noreturn]] void stop_out_of_memory() const;
};

#endif  // RSQLITE_SQLITEARROWCOLUMN_H
