#include "pch.h"
#include "SqliteArrowColumn.h"
#include "affinity.h"
#include "utf8.h"
#include <cmath>
#include <cstdint>
#include <cstring>
#include <stdexcept>

SqliteArrowColumn::SqliteArrowColumn(
  sqlite3_stmt* stmt_,
  const int j_,
  const std::string& name_,
  const ARROW_KIND fixed_kind
)
    : stmt(stmt_),
      j(j_),
      name(name_),
      kind(AK_UNDECIDED),
      fixed(false),
      pending_nulls(0) {
  if (fixed_kind != AK_UNDECIDED) {
    start(fixed_kind);
    fixed = true;
  }
}

ARROW_KIND SqliteArrowColumn::get_kind() const {
  return kind;
}

void SqliteArrowColumn::append() {
  const int column_type = sqlite3_column_type(stmt, j);
  if (column_type == SQLITE_NULL) {
    if (kind == AK_UNDECIDED) {
      ++pending_nulls;
    } else {
      append_null();
    }
    return;
  }

  if (kind == AK_UNDECIDED) {
    start(
      column_type == SQLITE_INTEGER ? AK_INT64
      : column_type == SQLITE_FLOAT ? AK_DOUBLE
      : column_type == SQLITE_TEXT  ? AK_STRING
                                    : AK_BINARY
    );
  }
  append_value(column_type);
}

void SqliteArrowColumn::finish() {
  if (kind != AK_UNDECIDED) {
    return;
  }
  // Every value of the chunk was NULL, also in a chunk of no rows
  start(kind_from_decltype());
}

void SqliteArrowColumn::set_schema(struct ArrowSchema* schema) const {
  enum ArrowType type;
  switch (kind) {
  case AK_NA:
    type = NANOARROW_TYPE_NA;
    break;
  case AK_INT64:
    type = NANOARROW_TYPE_INT64;
    break;
  case AK_DOUBLE:
    type = NANOARROW_TYPE_DOUBLE;
    break;
  case AK_STRING:
    type = NANOARROW_TYPE_STRING;
    break;
  case AK_BINARY:
    type = NANOARROW_TYPE_BINARY;
    break;
  case AK_UNDECIDED:
  default:
    throw std::runtime_error("Internal error: Arrow type not decided.");
  }

  check_arrow(ArrowSchemaSetType(schema, type), "Can't set Arrow type");
  check_arrow(ArrowSchemaSetName(schema, name.c_str()), "Can't set Arrow name");
}

void SqliteArrowColumn::move_to(struct ArrowArray* out) {
  array.move(out);
}

// Privates ////////////////////////////////////////////////////////////////////

ARROW_KIND SqliteArrowColumn::kind_from_decltype() const {
  const char* decl_type = sqlite3_column_decltype(stmt, j);
  if (decl_type == NULL) {
    return AK_NA;
  }

  switch (sqlite3AffinityType(decl_type)) {
  case SQLITE_AFF_INTEGER:
    return AK_INT64;
  case SQLITE_AFF_NUMERIC:
  case SQLITE_AFF_REAL:
    return AK_DOUBLE;
  case SQLITE_AFF_TEXT:
    return AK_STRING;
  default:
    return AK_BINARY;
  }
}

// Starts the array of the decided kind with the NULL values seen before
void SqliteArrowColumn::start(const ARROW_KIND kind_) {
  enum ArrowType type = kind_ == AK_INT64    ? NANOARROW_TYPE_INT64
                        : kind_ == AK_DOUBLE ? NANOARROW_TYPE_DOUBLE
                        : kind_ == AK_STRING ? NANOARROW_TYPE_STRING
                        : kind_ == AK_BINARY ? NANOARROW_TYPE_BINARY
                                             : NANOARROW_TYPE_NA;
  check_arrow(
    ArrowArrayInitFromType(array.get(), type),
    "Can't allocate Arrow array"
  );
  check_arrow(
    ArrowArrayStartAppending(array.get()),
    "Can't allocate Arrow array"
  );
  check_arrow(
    ArrowArrayAppendNull(array.get(), pending_nulls),
    "Can't append to Arrow array"
  );
  pending_nulls = 0;
  kind = kind_;
}

// Appends a value that is not NULL to the array of the decided kind,
// converted as the class comment describes
void SqliteArrowColumn::append_value(const int column_type) {
  switch (kind) {
  case AK_INT64:
    append_int64(column_type);
    break;

  case AK_DOUBLE:
    // Integers become the nearest double, text and blobs their leading real
    append_double(value_real(column_type));
    break;

  case AK_STRING:
  case AK_BINARY:
    append_bytes(column_type);
    break;

  case AK_NA:
    append_null();
    break;

  case AK_UNDECIDED:
    throw std::runtime_error("Internal error: Arrow type not decided.");
  }
}

void SqliteArrowColumn::append_int64(const int column_type) {
  if (column_type == SQLITE_FLOAT) {
    const double value = sqlite3_column_double(stmt, j);
    if (fixed) {
      append_truncated(value);
    } else {
      // The type is still open: a real widens the column
      promote_to_double();
      append_double(value);
    }
    return;
  }

  int64_t value = sqlite3_column_int64(stmt, j);
  bool fits = true;
  if (column_type != SQLITE_INTEGER) {
    fits = leading_integer_fits(value);
    if (!fixed) {
      // The reading as a real, for a real that may widen the column later
      // in this chunk, where it differs from the reading as an integer
      const double real = value_real(column_type);
      const double integer = static_cast<double>(value);
      if (!fits || std::memcmp(&real, &integer, sizeof(double)) != 0) {
        text_reals.push_back(std::make_pair(array->length, real));
      }
    }
  }

  if (!fits) {
    append_null();
    return;
  }
  check_arrow(
    ArrowArrayAppendInt(array.get(), value),
    "Can't append to Arrow array"
  );
}

// Appends the bytes of a value to a utf8 or binary column.
// A blob keeps its bytes, also in a utf8 column;
// text and numbers are read as UTF-8 text, also in a binary column,
// as dbFetch() reads them.
// In a utf8 column, text or a blob that isn't valid UTF-8 or holds a NUL byte
// is NULL; numbers render as ASCII.
void SqliteArrowColumn::append_bytes(const int column_type) {
  struct ArrowBufferView bytes;
  if (column_type == SQLITE_BLOB) {
    // The size of a blob needs no conversion, and comes first:
    // sqlite3_column_blob() gives NULL for a blob of no bytes,
    // and if it runs out of memory while expanding a zeroblob()
    bytes.size_bytes = sqlite3_column_bytes(stmt, j);
    bytes.data.data = sqlite3_column_blob(stmt, j);
    if (bytes.data.data == NULL) {
      if (bytes.size_bytes > 0) {
        stop_out_of_memory();
      }
      bytes.data.data = "";
    }
  } else {
    // sqlite3_column_text() converts the value,
    // and comes before sqlite3_column_bytes()
    bytes.data.data = value_text();
    bytes.size_bytes = sqlite3_column_bytes(stmt, j);
  }

  if (kind == AK_STRING &&
      (column_type == SQLITE_TEXT || column_type == SQLITE_BLOB) &&
      !rsqlite_is_utf8_string(
        bytes.data.as_char,
        static_cast<size_t>(bytes.size_bytes)
      )) {
    append_null();
    return;
  }

  // The data of the chunk so far, which the 32-bit offsets address
  const int64_t offset = ArrowArrayBuffer(array.get(), 2)->size_bytes;
  if (bytes.size_bytes > INT32_MAX - offset) {
    throw std::runtime_error(
      "Column `" + name +
      "`: the values of this Arrow chunk would exceed 2^31 - 1 bytes, " +
      "the limit of " + (kind == AK_STRING ? "a utf8" : "a binary") + " array."
    );
  }
  check_arrow(
    ArrowArrayAppendBytes(array.get(), bytes),
    "Can't append to Arrow array"
  );
}

void SqliteArrowColumn::append_null() {
  check_arrow(
    ArrowArrayAppendNull(array.get(), 1),
    "Can't append to Arrow array"
  );
}

void SqliteArrowColumn::append_double(const double value) {
  check_arrow(
    ArrowArrayAppendDouble(array.get(), value),
    "Can't append to Arrow array"
  );
}

// Appends a real to an int64 column, truncated toward zero as SQLite does it,
// but NULL where SQLite would saturate:
// casting a value outside the range, an infinity included, would be undefined
void SqliteArrowColumn::append_truncated(const double value) {
  // -2^63 and 2^63, both exact as doubles
  const double min = -9223372036854775808.0;
  const double max = 9223372036854775808.0;
  const double truncated = std::trunc(value);
  if (!(truncated >= min && truncated < max)) {
    append_null();
    return;
  }
  check_arrow(
    ArrowArrayAppendInt(array.get(), static_cast<int64_t>(truncated)),
    "Can't append to Arrow array"
  );
}

// Whether the magnitude of the integer at the start of `text` fits int64,
// read as SQLite reads text into an integer: after spaces and a sign,
// the digits up to the first other character
static bool digits_fit_int64(const char* text, const int size) {
  const char* end = text + size;
  while (text < end && (*text == ' ' || (*text >= '\t' && *text <= '\r'))) {
    ++text;
  }
  bool negative = false;
  if (text < end && (*text == '-' || *text == '+')) {
    negative = (*text == '-');
    ++text;
  }
  // A negative integer reaches the magnitude of INT64_MIN
  const uint64_t limit = negative ? UINT64_C(9223372036854775808) : INT64_MAX;
  uint64_t magnitude = 0;
  for (; text < end && *text >= '0' && *text <= '9'; ++text) {
    const unsigned digit = static_cast<unsigned>(*text - '0');
    if (magnitude > (limit - digit) / 10) {
      return false;
    }
    magnitude = magnitude * 10 + digit;
  }
  return true;
}

// Whether `value`, the reading of text or a blob as an integer by SQLite,
// is its leading integer: false where SQLite saturates it
bool SqliteArrowColumn::leading_integer_fits(const int64_t value) const {
  if (value != INT64_MAX && value != INT64_MIN) {
    return true;
  }
  // SQLite reads the digits as text in the encoding of the database
  const char* text = value_text();
  return digits_fit_int64(text, sqlite3_column_bytes(stmt, j));
}

// The current value as UTF-8 text, as SQLite converts it.
// For a value that isn't NULL, sqlite3_column_text() gives NULL
// only if the conversion runs out of memory.
const char* SqliteArrowColumn::value_text() const {
  const unsigned char* text = sqlite3_column_text(stmt, j);
  if (text == NULL) {
    stop_out_of_memory();
  }
  return reinterpret_cast<const char*>(text);
}

// The current value as SQLite reads it into a real, as for CAST(x AS REAL).
// sqlite3_column_double() reads text and blobs from a copy
// unless they are UTF-8 text with a terminating NUL:
// UTF-16 text takes about half its bytes there, and isn't converted to UTF-8,
// and a zeroblob() isn't expanded.
// It gives 0 if that copy runs out of memory,
// and only the error code of the connection tells,
// as for check_out_of_memory() in the data-frame path.
// Every step resets that code, but the first row of a chunk was stepped
// by the previous fetch, and a call on the connection in between
// may have left SQLITE_NOMEM there.
double SqliteArrowColumn::value_real(const int column_type) const {
  if (column_type != SQLITE_TEXT && column_type != SQLITE_BLOB) {
    return sqlite3_column_double(stmt, j);
  }

  sqlite3* conn = sqlite3_db_handle(stmt);
  if (sqlite3_errcode(conn) != SQLITE_NOMEM) {
    const double real = sqlite3_column_double(stmt, j);
    if (sqlite3_errcode(conn) == SQLITE_NOMEM) {
      stop_out_of_memory();
    }
    return real;
  }

  // With a code left from an earlier call, text is read as UTF-8 first,
  // which tells a failed conversion by its NULL pointer
  // and leaves sqlite3_column_double() no copy to make.
  // A blob isn't read as text, which would expand a zeroblob();
  // a failed copy then gives 0, and the next step fails.
  if (column_type == SQLITE_TEXT) {
    value_text();
  }
  return sqlite3_column_double(stmt, j);
}

// Rebuilds the int64 array of the chunk so far as a double array,
// with the nearest double of each integer,
// and the reading as a real of text and blobs where it differs
void SqliteArrowColumn::promote_to_double() {
  nanoarrow::UniqueArray ints;
  array.move(ints.get());
  const int64_t n = ints->length;
  const int64_t* values =
    reinterpret_cast<const int64_t*>(ArrowArrayBuffer(ints.get(), 1)->data);
  const struct ArrowBitmap* validity = ArrowArrayValidityBitmap(ints.get());
  const bool has_nulls = validity->buffer.size_bytes > 0;

  start(AK_DOUBLE);
  check_arrow(ArrowArrayReserve(array.get(), n), "Can't allocate Arrow array");
  std::vector<std::pair<int64_t, double> >::const_iterator text =
    text_reals.begin();
  for (int64_t i = 0; i < n; ++i) {
    if (text != text_reals.end() && text->first == i) {
      append_double((text++)->second);
    } else if (has_nulls && !ArrowBitGet(validity->buffer.data, i)) {
      append_null();
    } else {
      append_double(static_cast<double>(values[i]));
    }
  }
  // Read only while the type is int64
  std::vector<std::pair<int64_t, double> >().swap(text_reals);
}

void SqliteArrowColumn::stop_out_of_memory() const {
  throw std::runtime_error(
    "Column `" + name + "`: out of memory while reading a value."
  );
}
