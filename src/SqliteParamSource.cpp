#include "pch.h"
#include "SqliteParamSource.h"
#include "SqliteError.h"
#include "integer64.h"
#include "utf8.h"
#include <cmath>
#include <cstring>
#include <string>

SqliteParamSource::~SqliteParamSource() {}

// A value SQLite refuses to bind, such as one over its length limit,
// would otherwise be bound as NULL.
// The SqliteError carries SQLite's result code,
// so that read_ahead() can keep it like the error of a step.
void SqliteParamSource::check_bind(
  sqlite3_stmt* stmt,
  int pos,
  R_xlen_t row,
  int rc
) {
  if (rc == SQLITE_OK) {
    return;
  }

  sqlite3* conn = sqlite3_db_handle(stmt);
  throw SqliteError::from_connection(
    bind_error_prefix(stmt, pos, row) + ": " + sqlite3_errmsg(conn) + ".",
    conn,
    rc
  );
}

std::string SqliteParamSource::bind_error_prefix(
  sqlite3_stmt* stmt,
  int pos,
  R_xlen_t row
) {
  std::string message = "Can't bind parameter " + std::to_string(pos);
  const char* name = sqlite3_bind_parameter_name(stmt, pos);
  if (name != NULL) {
    message += std::string(" (") + name + ")";
  }
  return message + " in row " + std::to_string(row + 1);
}

// SqliteListParamSource ///////////////////////////////////////////////////////

namespace {

const char* const list_type_error =
  "Can only bind lists of raw vectors (or NULL)";

std::string vector_type_error(SEXP value) {
  return std::string("Don't know how to handle parameter of type ") +
         Rf_type2char(TYPEOF(value)) + ".";
}

}  // namespace

SqliteListParamSource::SqliteListParamSource(const cpp11::list& params_)
    : params(params_), i(0), n(0) {
  if (params.size() > 0) {
    n = Rf_xlength(params[0]);
  }
  for (R_xlen_t j = 0; j < params.size(); ++j) {
    check_type(params[j]);
  }
}

// The vectors that bind_parameter() can bind:
// logical, integer, integer64, double, character,
// and lists of raw vectors or NULL
void SqliteListParamSource::check_type(SEXP value_) {
  switch (TYPEOF(value_)) {
  case LGLSXP:
  case INTSXP:
  case REALSXP:
  case STRSXP:
    return;
  case VECSXP:
    for (R_xlen_t k = 0; k < Rf_xlength(value_); ++k) {
      const SEXPTYPE type = TYPEOF(VECTOR_ELT(value_, k));
      if (type != NILSXP && type != RAWSXP) {
        throw SqliteError(list_type_error, SQLITE_ERROR);
      }
    }
    return;
  default:
    throw SqliteError(vector_type_error(value_), SQLITE_ERROR);
  }
}

bool SqliteListParamSource::bind_next_row(sqlite3_stmt* stmt) {
  if (i >= n) {
    return false;
  }

  // Advances before binding, as the result did,
  // so that a set that fails to bind isn't bound again by the next call
  const R_xlen_t row = i++;

  // Until the error of a value is read, see ConnectionMutex
  ConnectionMutex lock(sqlite3_db_handle(stmt));
  sqlite3_reset(stmt);
  sqlite3_clear_bindings(stmt);

  for (R_xlen_t j = 0; j < params.size(); ++j) {
    // sqlite parameters are 1-indexed
    bind_parameter(stmt, (int)j + 1, row, params[j]);
  }

  return true;
}

bool SqliteListParamSource::next_row_calls_r() const {
  return i < n;
}

void SqliteListParamSource::bind_parameter(
  sqlite3_stmt* stmt,
  int pos,
  R_xlen_t row,
  SEXP value_
) const {
  int rc = SQLITE_OK;
  if (TYPEOF(value_) == LGLSXP) {
    int value = LOGICAL(value_)[row];
    if (value == NA_LOGICAL) {
      rc = sqlite3_bind_null(stmt, pos);
    } else {
      rc = sqlite3_bind_int(stmt, pos, value);
    }
  } else if (TYPEOF(value_) == INT64SXP && Rf_inherits(value_, "integer64")) {
    int64_t value = INTEGER64(value_)[row];
    if (value == NA_INTEGER64) {
      rc = sqlite3_bind_null(stmt, pos);
    } else {
      rc = sqlite3_bind_int64(stmt, pos, value);
    }
  } else if (TYPEOF(value_) == INTSXP) {
    int value = INTEGER(value_)[row];
    if (value == NA_INTEGER) {
      rc = sqlite3_bind_null(stmt, pos);
    } else {
      rc = sqlite3_bind_int(stmt, pos, value);
    }
  } else if (TYPEOF(value_) == REALSXP) {
    double value = REAL(value_)[row];
    if (value == NA_REAL) {
      rc = sqlite3_bind_null(stmt, pos);
    } else {
      rc = sqlite3_bind_double(stmt, pos, value);
    }
  } else if (TYPEOF(value_) == STRSXP) {
    SEXP value = STRING_ELT(value_, row);
    if (value == NA_STRING) {
      rc = sqlite3_bind_null(stmt, pos);
    } else {
      rc = sqlite3_bind_text(stmt, pos, CHAR(value), -1, SQLITE_TRANSIENT);
    }
  } else if (TYPEOF(value_) == VECSXP) {
    SEXP value = VECTOR_ELT(value_, row);
    if (TYPEOF(value) == NILSXP) {
      rc = sqlite3_bind_null(stmt, pos);
    } else if (TYPEOF(value) == RAWSXP) {
      rc = sqlite3_bind_blob(
        stmt,
        pos,
        RAW(value),
        Rf_length(value),
        SQLITE_TRANSIENT
      );
    } else {
      // Refused by check_type() already
      throw SqliteError(list_type_error, SQLITE_ERROR);
    }
  } else {
    throw SqliteError(vector_type_error(value_), SQLITE_ERROR);
  }

  check_bind(stmt, pos, row, rc);
}

// SqliteArrowParamSource //////////////////////////////////////////////////////

namespace {

// Calls `callback` of `stream` and throws its error as a SqliteError
// with SQLITE_ERROR, prefixed with `what`,
// so that it fails like a value that can't be bound.
// An R error that leaves the callback by a longjmp,
// as from a stream implemented in R,
// becomes a cpp11::unwind_exception, which unwinds the C++ frames
// and continues at the entry point.
// On R's main thread only, see SqliteArrowParamSource::next_row_calls_r().
template <typename Callback>
void call_stream(
  struct ArrowArrayStream* stream,
  Callback callback,
  const char* what
) {
  int code = 0;
  std::string message;
  cpp11::unwind_protect([&] {
    code = callback();
    if (code != 0) {
      const char* last_error = stream->get_last_error(stream);
      message = last_error != NULL ? last_error : strerror(code);
    }
  });
  if (code != 0) {
    throw SqliteError(std::string(what) + ": " + message, SQLITE_ERROR);
  }
}

// The types that bind to a storage class of SQLite,
// as dbBind() binds the R vectors that nanoarrow converts them to:
// dates, times, timestamps and durations as the numbers in R's Date, hms,
// POSIXct and difftime, see scale_of().
// Unlike these vectors, uint32, int64 and uint64 bind as integers,
// which nanoarrow converts to doubles
bool can_bind(enum ArrowType type) {
  switch (type) {
  case NANOARROW_TYPE_NA:
  case NANOARROW_TYPE_BOOL:
  case NANOARROW_TYPE_INT8:
  case NANOARROW_TYPE_UINT8:
  case NANOARROW_TYPE_INT16:
  case NANOARROW_TYPE_UINT16:
  case NANOARROW_TYPE_INT32:
  case NANOARROW_TYPE_UINT32:
  case NANOARROW_TYPE_INT64:
  case NANOARROW_TYPE_UINT64:
  case NANOARROW_TYPE_HALF_FLOAT:
  case NANOARROW_TYPE_FLOAT:
  case NANOARROW_TYPE_DOUBLE:
  case NANOARROW_TYPE_STRING:
  case NANOARROW_TYPE_LARGE_STRING:
  case NANOARROW_TYPE_BINARY:
  case NANOARROW_TYPE_LARGE_BINARY:
  case NANOARROW_TYPE_DATE32:
  case NANOARROW_TYPE_DATE64:
  case NANOARROW_TYPE_TIME32:
  case NANOARROW_TYPE_TIME64:
  case NANOARROW_TYPE_TIMESTAMP:
  case NANOARROW_TYPE_DURATION:
    return true;
  default:
    return false;
  }
}

// The factor that nanoarrow multiplies a temporal value with
// to convert it to R, with the same constants, so that a value binds
// the very double that dbBind() binds for the converted vector:
// days for date32 (Date), seconds since the epoch for date64 and timestamp
// (POSIXct, whatever the time zone), seconds since midnight for time32
// and time64 (hms) and seconds for duration (difftime in seconds).
// 1 for date32 and the types that aren't temporal.
double scale_of(const struct ArrowSchemaView& type) {
  switch (type.type) {
  case NANOARROW_TYPE_DATE64:
    return 1e-3;
  case NANOARROW_TYPE_TIME32:
  case NANOARROW_TYPE_TIME64:
  case NANOARROW_TYPE_TIMESTAMP:
  case NANOARROW_TYPE_DURATION:
    switch (type.time_unit) {
    case NANOARROW_TIME_UNIT_MILLI:
      return 1e-3;
    case NANOARROW_TIME_UNIT_MICRO:
      return 1e-6;
    case NANOARROW_TIME_UNIT_NANO:
      return 1e-9;
    default:
      return 1;
    }
  default:
    return 1;
  }
}

// The value of the IEEE 754 binary16 `bits`.
// Unlike ArrowHalfFloatToFloat() of nanoarrow 0.9.0,
// which R's nanoarrow uses to convert half floats,
// this decodes subnormals as their mantissa times 2^-24
// rather than as subnormals of a float.
// A NaN binds NULL, as SQLite binds any NaN.
double half_float_to_double(uint16_t bits) {
  const int exponent = (bits >> 10) & 0x1f;
  const int mantissa = bits & 0x3ff;
  double value;
  if (exponent == 0) {
    value = std::ldexp(static_cast<double>(mantissa), -24);
  } else if (exponent == 0x1f) {
    value = mantissa == 0 ? HUGE_VAL : std::nan("");
  } else {
    value = std::ldexp(static_cast<double>(mantissa + 0x400), exponent - 25);
  }
  return (bits & 0x8000) != 0 ? -value : value;
}

// Whether the offsets of the value of `row` of `values`,
// a utf8 or binary array or a dictionary of one,
// are negative, decreasing or beyond the data,
// which the full validation in next_array() checks for every value.
// A null value has none; next_array() has checked the dictionary indices.
bool offsets_outside_data(const struct ArrowArrayView* values, int64_t row) {
  if (ArrowArrayViewIsNull(values, row)) {
    return false;
  }
  if (values->dictionary != NULL) {
    row = ArrowArrayViewGetIntUnsafe(values, row);
    values = values->dictionary;
    if (ArrowArrayViewIsNull(values, row)) {
      return false;
    }
  }

  const int64_t k = values->offset + row;
  int64_t start, end;
  switch (values->storage_type) {
  case NANOARROW_TYPE_STRING:
  case NANOARROW_TYPE_BINARY:
    start = values->buffer_views[1].data.as_int32[k];
    end = values->buffer_views[1].data.as_int32[k + 1];
    break;
  case NANOARROW_TYPE_LARGE_STRING:
  case NANOARROW_TYPE_LARGE_BINARY:
    start = values->buffer_views[1].data.as_int64[k];
    end = values->buffer_views[1].data.as_int64[k + 1];
    break;
  default:
    return false;
  }
  return start < 0 || end < start || end > values->buffer_views[2].size_bytes;
}

// The type of the values that a column of the type `child` binds:
// a dictionary binds its values, with indices of any integer type
void view_bound_type(
  const struct ArrowSchema* child,
  struct ArrowSchemaView* type
) {
  struct ArrowError error;
  ArrowErrorInit(&error);
  check_arrow(
    ArrowSchemaViewInit(type, child, &error),
    "Can't read the schema of the Arrow parameters",
    &error
  );
  if (type->type == NANOARROW_TYPE_DICTIONARY) {
    check_arrow(
      ArrowSchemaViewInit(type, child->dictionary, &error),
      "Can't read the schema of the Arrow parameters",
      &error
    );
  }
}

}  // namespace

bool SqliteArrowParamSource::can_bind_column(const struct ArrowSchema* child) {
  struct ArrowSchemaView type;
  view_bound_type(child, &type);
  return can_bind(type.type);
}

// The checks need only the schema, so that bind_arrow_stream() in R
// can make them before it reads a stream to its end
std::vector<SqliteArrowParamType> SqliteArrowParamSource::check_types(
  sqlite3_stmt* stmt,
  const struct ArrowSchema* schema,
  const std::vector<int>& indexes
) {
  // bind_arrow_stream() in R checks that the stream is of struct arrays
  std::vector<SqliteArrowParamType> types;
  for (size_t k = 0; k < indexes.size(); ++k) {
    if (indexes[k] < 0 || indexes[k] >= schema->n_children) {
      throw std::runtime_error("Internal error: parameter index out of range.");
    }
    const struct ArrowSchema* child = schema->children[indexes[k]];
    struct ArrowSchemaView type;
    view_bound_type(child, &type);
    if (!can_bind(type.type)) {
      const int pos = static_cast<int>(k) + 1;
      std::string message = "Can't bind parameter " + std::to_string(pos);
      const char* name = sqlite3_bind_parameter_name(stmt, pos);
      if (name != NULL) {
        message += std::string(" (") + name + ")";
      }
      char type_name[256];
      ArrowSchemaToString(child, type_name, sizeof(type_name), 1);
      throw SqliteError(
        message + " of Arrow type " + type_name + ".",
        SQLITE_ERROR
      );
    }
    SqliteArrowParamType param_type = { type.type, scale_of(type) };
    types.push_back(param_type);
  }
  return types;
}

SqliteArrowParamSource::SqliteArrowParamSource(
  sqlite3_stmt* stmt,
  struct ArrowArrayStream* stream_,
  const std::vector<int>& indexes_
)
    : indexes(indexes_),
      i(0),
      sets(0),
      ended(false),
      next_read_array(0),
      read_all(false) {
  call_stream(
    stream_,
    [&] { return stream_->get_schema(stream_, schema.get()); },
    "Can't read the schema of the Arrow parameters"
  );
  types = check_types(stmt, schema.get(), indexes);

  struct ArrowError error;
  ArrowErrorInit(&error);
  check_arrow(
    ArrowArrayViewInitFromSchema(view.get(), schema.get(), &error),
    "Can't read the schema of the Arrow parameters",
    &error
  );

  ArrowArrayStreamMove(stream_, stream.get());
}

bool SqliteArrowParamSource::bind_next_row(sqlite3_stmt* stmt) {
  if (ended) {
    return false;
  }
  // Empty arrays bind nothing
  while (array->release == NULL || i >= array->length) {
    if (!next_array(stmt)) {
      return false;
    }
  }

  // Advances before binding,
  // so that a set that fails to bind isn't bound again by the next call
  const int64_t row = i++;
  const int64_t set = sets++;

  // Until the error of a value is read, see ConnectionMutex
  ConnectionMutex lock(sqlite3_db_handle(stmt));
  sqlite3_reset(stmt);
  sqlite3_clear_bindings(stmt);

  // A null struct row binds NULL to every placeholder,
  // as sqlite3_clear_bindings() left them,
  // unlike the data frame that nanoarrow converts the array to,
  // which keeps the values of the children
  if (!ArrowArrayViewIsNull(view.get(), row)) {
    for (size_t k = 0; k < indexes.size(); ++k) {
      // sqlite parameters are 1-indexed;
      // the offset of the struct array applies to its children,
      // whose views add only their own offsets
      bind_parameter(stmt, static_cast<int>(k) + 1, view->offset + row, set);
    }
  }

  return true;
}

bool SqliteArrowParamSource::next_row_calls_r() const {
  return !ended && (array->release == NULL || i >= array->length) &&
         next_read_array >= read_arrays.size() && !read_all;
}

void SqliteArrowParamSource::read_to_end() {
  if (ended || read_all) {
    return;
  }
  struct ArrowArrayStream* s = stream.get();
  while (true) {
    nanoarrow::UniqueArray next;
    try {
      call_stream(
        s,
        [&] { return s->get_next(s, next.get()); },
        "Can't read the Arrow parameters"
      );
    } catch (const SqliteError& e) {
      read_error = e.what();
      read_all = true;
      return;
    }
    if (next->release == NULL) {
      read_all = true;
      return;
    }
    read_arrays.push_back(std::move(next));
  }
}

// Reads the next array of the stream, or returns false at its end.
// A failure throws a SqliteError, like a value that can't be bound.
// The arrays that read_to_end() read come first, without R.
bool SqliteArrowParamSource::next_array(sqlite3_stmt* stmt) {
  array.reset();
  i = 0;
  if (next_read_array < read_arrays.size()) {
    read_arrays[next_read_array++].move(array.get());
  } else if (read_all) {
    if (!read_error.empty()) {
      throw SqliteError(read_error, SQLITE_ERROR);
    }
  } else {
    struct ArrowArrayStream* s = stream.get();
    call_stream(
      s,
      [&] { return s->get_next(s, array.get()); },
      "Can't read the Arrow parameters"
    );
  }
  if (array->release == NULL) {
    ended = true;
    return false;
  }

  struct ArrowError error;
  ArrowErrorInit(&error);
  if (ArrowArrayViewSetArray(view.get(), array.get(), &error) == NANOARROW_OK) {
    check_dictionary_indexes(stmt);
    // The full validation also checks every offset of utf8 and binary arrays,
    // which the default one checks only at the ends.
    // Its message names neither the parameter nor the row.
    if (ArrowArrayViewValidate(
          view.get(),
          NANOARROW_VALIDATION_LEVEL_FULL,
          &error
        ) == NANOARROW_OK) {
      return true;
    }
    check_offsets(stmt);
  }
  throw SqliteError(
    std::string("Invalid Arrow parameters: ") + error.message,
    SQLITE_ERROR
  );
}

// Checks the dictionary index of each row of the current array,
// before the full validation, which would also refuse an index out of range,
// but names neither the parameter nor the row,
// and reads a uint64 index beyond INT64_MAX as a negative number.
// The rows are those of the struct array, also null ones,
// and are counted across the arrays of the stream.
void SqliteArrowParamSource::check_dictionary_indexes(
  sqlite3_stmt* stmt
) const {
  for (size_t k = 0; k < indexes.size(); ++k) {
    const struct ArrowArrayView* values = view->children[indexes[k]];
    if (values->dictionary == NULL) {
      continue;
    }
    const uint64_t n = static_cast<uint64_t>(values->dictionary->length);
    for (int64_t r = 0; r < view->length; ++r) {
      const int64_t row = view->offset + r;
      if (ArrowArrayViewIsNull(values, row)) {
        continue;
      }
      std::string index;
      if (values->storage_type == NANOARROW_TYPE_UINT64) {
        const uint64_t value = ArrowArrayViewGetUIntUnsafe(values, row);
        if (value < n) {
          continue;
        }
        index = std::to_string(value);
      } else {
        const int64_t value = ArrowArrayViewGetIntUnsafe(values, row);
        if (value >= 0 && static_cast<uint64_t>(value) < n) {
          continue;
        }
        index = std::to_string(value);
      }
      throw SqliteError(
        bind_error_prefix(stmt, static_cast<int>(k) + 1, sets + r) +
          ": the dictionary index " + index + " is out of range for " +
          std::to_string(n) + " values.",
        SQLITE_ERROR
      );
    }
  }
}

// After the full validation of the current array has failed,
// fails for the first row with a utf8 or binary value whose offsets
// point outside the data, naming its parameter and its row,
// counted across the arrays of the stream.
// Returns if no row binds such a value,
// as for one under a null row of the struct array.
void SqliteArrowParamSource::check_offsets(sqlite3_stmt* stmt) const {
  for (int64_t r = 0; r < view->length; ++r) {
    if (ArrowArrayViewIsNull(view.get(), r)) {
      continue;
    }
    for (size_t k = 0; k < indexes.size(); ++k) {
      if (offsets_outside_data(view->children[indexes[k]], view->offset + r)) {
        throw SqliteError(
          bind_error_prefix(stmt, static_cast<int>(k) + 1, sets + r) +
            ": the offsets of its value point outside the data.",
          SQLITE_ERROR
        );
      }
    }
  }
}

// Binds the value of `row` of the child of placeholder `pos`
// for the 0-based parameter set `set`;
// a null leaves the NULL of sqlite3_clear_bindings().
// A value SQLite refuses fails as for SqliteListParamSource.
void SqliteArrowParamSource::bind_parameter(
  sqlite3_stmt* stmt,
  int pos,
  int64_t row,
  int64_t set
) const {
  const SqliteArrowParamType& param_type = types[pos - 1];
  const enum ArrowType type = param_type.type;
  const struct ArrowArrayView* values = view->children[indexes[pos - 1]];
  if (ArrowArrayViewIsNull(values, row)) {
    return;
  }
  // A dictionary binds the value its index points to, or NULL.
  // next_array() has checked the indices.
  if (values->dictionary != NULL) {
    row = ArrowArrayViewGetIntUnsafe(values, row);
    values = values->dictionary;
    if (ArrowArrayViewIsNull(values, row)) {
      return;
    }
  }
  if (type == NANOARROW_TYPE_NA) {
    return;
  }

  int rc = SQLITE_OK;
  switch (type) {
  case NANOARROW_TYPE_UINT64:
    {
      uint64_t value = ArrowArrayViewGetUIntUnsafe(values, row);
      if (value > static_cast<uint64_t>(INT64_MAX)) {
        throw SqliteError(
          bind_error_prefix(stmt, pos, set) + ": the value " +
            std::to_string(value) +
            " is beyond the range of a signed 64-bit integer.",
          SQLITE_ERROR
        );
      }
      rc = sqlite3_bind_int64(stmt, pos, static_cast<sqlite3_int64>(value));
      break;
    }
  case NANOARROW_TYPE_HALF_FLOAT:
    rc = sqlite3_bind_double(
      stmt,
      pos,
      half_float_to_double(
        values->buffer_views[1].data.as_uint16[values->offset + row]
      )
    );
    break;
  case NANOARROW_TYPE_FLOAT:
  case NANOARROW_TYPE_DOUBLE:
    rc = sqlite3_bind_double(
      stmt,
      pos,
      ArrowArrayViewGetDoubleUnsafe(values, row)
    );
    break;
  case NANOARROW_TYPE_DATE32:
  case NANOARROW_TYPE_DATE64:
  case NANOARROW_TYPE_TIME32:
  case NANOARROW_TYPE_TIME64:
  case NANOARROW_TYPE_TIMESTAMP:
  case NANOARROW_TYPE_DURATION:
    // As nanoarrow converts the value: to a double, then scaled,
    // which a division by the units per second would round differently
    rc = sqlite3_bind_double(
      stmt,
      pos,
      ArrowArrayViewGetDoubleUnsafe(values, row) * param_type.scale
    );
    break;
  case NANOARROW_TYPE_STRING:
  case NANOARROW_TYPE_LARGE_STRING:
    {
      struct ArrowStringView text = ArrowArrayViewGetStringUnsafe(values, row);
      // Text beyond SQLite's length limit fails unread,
      // as sqlite3_bind_text64() would refuse it.
      // Like SQLite, this compares the size in UTF-8:
      // on a UTF-16 database, text whose conversion exceeds the limit
      // can still fail later with SQLITE_TOOBIG.
      if (text.size_bytes >
          sqlite3_limit(sqlite3_db_handle(stmt), SQLITE_LIMIT_LENGTH, -1)) {
        throw SqliteError(
          bind_error_prefix(stmt, pos, set) + ": " +
            sqlite3_errstr(SQLITE_TOOBIG) + ".",
          SQLITE_TOOBIG
        );
      }
      // SQLite would store such text as it is,
      // and a NUL byte would end it when it is read
      const size_t size = static_cast<size_t>(text.size_bytes);
      if (size > 0 && memchr(text.data, '\0', size) != NULL) {
        throw SqliteError(
          bind_error_prefix(stmt, pos, set) + ": the text contains a NUL byte.",
          SQLITE_ERROR
        );
      }
      if (!rsqlite_is_utf8_string(text.data, size)) {
        throw SqliteError(
          bind_error_prefix(stmt, pos, set) + ": the text isn't valid UTF-8.",
          SQLITE_ERROR
        );
      }
      // An empty value may have no data, which would bind NULL
      rc = sqlite3_bind_text64(
        stmt,
        pos,
        text.size_bytes > 0 ? text.data : "",
        static_cast<sqlite3_uint64>(text.size_bytes),
        SQLITE_TRANSIENT,
        SQLITE_UTF8
      );
      break;
    }
  case NANOARROW_TYPE_BINARY:
  case NANOARROW_TYPE_LARGE_BINARY:
    {
      struct ArrowBufferView bytes = ArrowArrayViewGetBytesUnsafe(values, row);
      if (bytes.size_bytes == 0) {
        // An empty blob, not NULL
        rc = sqlite3_bind_zeroblob(stmt, pos, 0);
      } else {
        rc = sqlite3_bind_blob64(
          stmt,
          pos,
          bytes.data.data,
          static_cast<sqlite3_uint64>(bytes.size_bytes),
          SQLITE_TRANSIENT
        );
      }
      break;
    }
  default:
    // Booleans and the other integers, see can_bind()
    rc = sqlite3_bind_int64(stmt, pos, ArrowArrayViewGetIntUnsafe(values, row));
    break;
  }
  check_bind(stmt, pos, set, rc);
}
