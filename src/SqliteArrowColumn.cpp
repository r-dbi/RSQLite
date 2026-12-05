#include "pch.h"
#include "SqliteArrowColumn.h"
#include "affinity.h"
#include <cmath>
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
  switch (column_type) {
  case SQLITE_NULL:
    if (kind == AK_UNDECIDED) {
      ++pending_nulls;
    } else {
      append_null();
    }
    break;

  case SQLITE_INTEGER:
    append_integer();
    break;

  case SQLITE_FLOAT:
    append_real();
    break;

  case SQLITE_TEXT:
    stop_unsupported("text");

  default:
    stop_unsupported("blob");
  }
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
    stop_unsupported("text");
  default:
    stop_unsupported("blob");
  }
}

// Starts the array of the decided kind with the NULL values seen before
void SqliteArrowColumn::start(const ARROW_KIND kind_) {
  enum ArrowType type = kind_ == AK_INT64    ? NANOARROW_TYPE_INT64
                        : kind_ == AK_DOUBLE ? NANOARROW_TYPE_DOUBLE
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

void SqliteArrowColumn::append_integer() {
  const int64_t value = sqlite3_column_int64(stmt, j);
  switch (kind) {
  case AK_UNDECIDED:
    start(AK_INT64);
    // fallthrough
  case AK_INT64:
    check_arrow(
      ArrowArrayAppendInt(array.get(), value),
      "Can't append to Arrow array"
    );
    break;

  case AK_DOUBLE:
    // The nearest double, see the class comment
    append_double(static_cast<double>(value));
    break;

  case AK_NA:
    append_null();
    break;
  }
}

void SqliteArrowColumn::append_real() {
  const double value = sqlite3_column_double(stmt, j);
  switch (kind) {
  case AK_UNDECIDED:
    start(AK_DOUBLE);
    append_double(value);
    break;

  case AK_INT64:
    if (fixed) {
      append_truncated(value);
    } else {
      // The type is still open: a real widens the column
      promote_to_double();
      append_double(value);
    }
    break;

  case AK_DOUBLE:
    append_double(value);
    break;

  case AK_NA:
    append_null();
    break;
  }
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

// Rebuilds the int64 array of the chunk so far as a double array,
// with the nearest double of each integer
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
  for (int64_t i = 0; i < n; ++i) {
    if (has_nulls && !ArrowBitGet(validity->buffer.data, i)) {
      append_null();
    } else {
      append_double(static_cast<double>(values[i]));
    }
  }
}

void SqliteArrowColumn::stop_unsupported(const char* type) const {
  throw std::runtime_error(
    "Column `" + name + "`: Arrow arrays of " + type +
    " values are not supported yet."
  );
}
