#include "pch.h"
#include "SqliteArrowColumn.h"
#include "SqliteColumnDataSource.h"
#include "affinity.h"
#include "utf8.h"
#include <cfloat>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <stdexcept>
#include <string>

// Whether a double holds `value` exactly, as it does up to 2^53 in magnitude
static bool double_holds(const int64_t value) {
  const double real = static_cast<double>(value);
  // 2^63 is beyond int64, and casting it back would be undefined
  return real < 9223372036854775808.0 && static_cast<int64_t>(real) == value;
}

// Whether a float holds `value` exactly, as it does up to 2^24 in magnitude
static bool float_holds(const int64_t value) {
  const float real = static_cast<float>(value);
  return real < 9223372036854775808.0f && static_cast<int64_t>(real) == value;
}

// The Arrow type of a kind, see set_schema()
static enum ArrowType arrow_type(const ARROW_KIND kind) {
  switch (kind) {
  case AK_NA:
    return NANOARROW_TYPE_NA;
  case AK_BOOL:
    return NANOARROW_TYPE_BOOL;
  case AK_INT8:
    return NANOARROW_TYPE_INT8;
  case AK_INT16:
    return NANOARROW_TYPE_INT16;
  case AK_INT32:
    return NANOARROW_TYPE_INT32;
  case AK_INT64:
    return NANOARROW_TYPE_INT64;
  case AK_UINT8:
    return NANOARROW_TYPE_UINT8;
  case AK_UINT16:
    return NANOARROW_TYPE_UINT16;
  case AK_UINT32:
    return NANOARROW_TYPE_UINT32;
  case AK_UINT64:
    return NANOARROW_TYPE_UINT64;
  case AK_FLOAT:
    return NANOARROW_TYPE_FLOAT;
  case AK_DOUBLE:
    return NANOARROW_TYPE_DOUBLE;
  case AK_STRING:
    return NANOARROW_TYPE_STRING;
  case AK_BINARY:
    return NANOARROW_TYPE_BINARY;
  case AK_LARGE_STRING:
    return NANOARROW_TYPE_LARGE_STRING;
  case AK_LARGE_BINARY:
    return NANOARROW_TYPE_LARGE_BINARY;
  case AK_DATE32:
    return NANOARROW_TYPE_DATE32;
  case AK_DATE64:
    return NANOARROW_TYPE_DATE64;
  case AK_TIME32:
    return NANOARROW_TYPE_TIME32;
  case AK_TIME64:
    return NANOARROW_TYPE_TIME64;
  case AK_TIMESTAMP:
    return NANOARROW_TYPE_TIMESTAMP;
  case AK_DURATION:
    return NANOARROW_TYPE_DURATION;
  case AK_UNDECIDED:
  default:
    throw std::runtime_error("Internal error: Arrow type not decided.");
  }
}

// The kinds whose arrays hold UTF-8 text
static bool is_utf8_kind(const ARROW_KIND kind) {
  return kind == AK_STRING || kind == AK_LARGE_STRING;
}

// The kinds of times of day
static bool is_time_of_day_kind(const ARROW_KIND kind) {
  return kind == AK_TIME32 || kind == AK_TIME64;
}

// The units of a time, timestamp or duration in a second
static int64_t units_per_second(const ARROW_UNIT unit) {
  switch (unit) {
  case AU_SECOND:
    return 1;
  case AU_MILLI:
    return 1000;
  case AU_MICRO:
    return 1000000;
  case AU_NANO:
  default:
    return 1000000000;
  }
}

static enum ArrowTimeUnit arrow_time_unit(const ARROW_UNIT unit) {
  switch (unit) {
  case AU_SECOND:
    return NANOARROW_TIME_UNIT_SECOND;
  case AU_MILLI:
    return NANOARROW_TIME_UNIT_MILLI;
  case AU_MICRO:
    return NANOARROW_TIME_UNIT_MICRO;
  case AU_NANO:
  default:
    return NANOARROW_TIME_UNIT_NANO;
  }
}

static const char* unit_name(const ARROW_UNIT unit) {
  switch (unit) {
  case AU_SECOND:
    return "s";
  case AU_MILLI:
    return "ms";
  case AU_MICRO:
    return "us";
  case AU_NANO:
  default:
    return "ns";
  }
}

SqliteArrowColumn::SqliteArrowColumn(
  sqlite3_stmt* stmt_,
  const int j_,
  const std::string& name_,
  const ArrowColumnType& fixed_type,
  const bool with_alt_types,
  const ARROW_INTEGERS integers_
)
    : stmt(stmt_),
      j(j_),
      name(name_),
      kind(AK_UNDECIDED),
      unit(AU_MICRO),
      fixed(false),
      integers(integers_),
      pending_nulls(0),
      bytes_read(false),
      bytes_valid(true),
      value_size(0) {
  bytes.data.data = NULL;
  bytes.size_bytes = 0;
  if (fixed_type.kind != AK_UNDECIDED) {
    start(fixed_type);
    fixed = true;
  } else if (with_alt_types) {
    const ArrowColumnType declared = temporal_type_from_decltype();
    if (declared.kind != AK_UNDECIDED) {
      start(declared);
    }
  }
}

ArrowColumnType SqliteArrowColumn::get_type() const {
  return ArrowColumnType(kind, unit, timezone);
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
  if (kind == AK_UNDECIDED) {
    // Every value of the chunk was NULL, also in a chunk of no rows
    start(kind_from_decltype());
  } else if (kind == AK_INT64 && !fixed && integers != AI_INT64) {
    settle_integers();
  }
  // The text and blobs of an int64 column that no real widened
  coercions.add(open_texts);
  open_texts.clear();
  std::vector<std::pair<int64_t, double> >().swap(text_reals);

  // The bits past the last row in the last byte of the validity bitmap,
  // which nanoarrow leaves uninitialized when the bitmap grows,
  // are zeroed, so that a consumer that copies the byte,
  // such as the writer of an IPC stream, copies defined values
  struct ArrowBitmap* validity = ArrowArrayValidityBitmap(array.get());
  const int64_t tail_bits = validity->size_bits % 8;
  if (tail_bits != 0) {
    validity->buffer.data[validity->size_bits / 8] &=
      static_cast<uint8_t>((1u << tail_bits) - 1);
  }
}

void SqliteArrowColumn::set_schema(struct ArrowSchema* schema) const {
  const enum ArrowType type = arrow_type(kind);
  if (is_time_of_day_kind(kind) || kind == AK_TIMESTAMP ||
      kind == AK_DURATION) {
    check_arrow(
      ArrowSchemaSetTypeDateTime(
        schema,
        type,
        arrow_time_unit(unit),
        timezone.empty() ? NULL : timezone.c_str()
      ),
      "Can't set Arrow type"
    );
  } else {
    check_arrow(ArrowSchemaSetType(schema, type), "Can't set Arrow type");
  }
  check_arrow(ArrowSchemaSetName(schema, name.c_str()), "Can't set Arrow name");
}

void SqliteArrowColumn::move_to(struct ArrowArray* out) {
  array.move(out);
}

void SqliteArrowColumn::append_coercions(
  std::vector<ArrowCoercion>& out
) const {
  coercions.append_to(out, name, type_name().c_str());
  digit_texts.append_to(out, name, "int64");
}

// Privates ////////////////////////////////////////////////////////////////////

ARROW_KIND SqliteArrowColumn::kind_from_decltype() const {
  const char* decl_type = sqlite3_column_decltype(stmt, j);
  if (decl_type == NULL) {
    return AK_NA;
  }

  switch (sqlite3AffinityType(decl_type)) {
  case SQLITE_AFF_INTEGER:
    // As dbFetch() reads such a column, see settle_integers()
    return integers == AI_INT64 ? AK_INT64 : AK_INT32;
  case SQLITE_AFF_NUMERIC:
  case SQLITE_AFF_REAL:
    return AK_DOUBLE;
  case SQLITE_AFF_TEXT:
    return AK_STRING;
  default:
    return AK_BINARY;
  }
}

// The type of a column declared DATE, TIME, DATETIME or TIMESTAMP
// as get_data_type() decides it for dbFetch() with `extended_types`:
// date32, time64[us] or timestamp[us, UTC];
// of the kind AK_UNDECIDED for any other column
ArrowColumnType SqliteArrowColumn::temporal_type_from_decltype() const {
  switch (SqliteColumnDataSource::datatype_from_decltype(
    sqlite3_column_decltype(stmt, j),
    true
  )) {
  case DT_DATE:
    return AK_DATE32;
  case DT_TIME:
    return ArrowColumnType(AK_TIME64, AU_MICRO);
  case DT_DATETIME:
    return ArrowColumnType(AK_TIMESTAMP, AU_MICRO, "UTC");
  default:
    return AK_UNDECIDED;
  }
}

// Starts the array of the decided type with the NULL values seen before,
// in the storage type of the Arrow type that set_schema() gives
void SqliteArrowColumn::start(const ArrowColumnType& type_) {
  const ARROW_KIND kind_ = type_.kind;
  const enum ArrowType type = (kind_ == AK_DATE32 || kind_ == AK_TIME32)
                                ? NANOARROW_TYPE_INT32
                              : (kind_ == AK_DATE64 || kind_ == AK_TIME64 ||
                                 kind_ == AK_TIMESTAMP || kind_ == AK_DURATION)
                                ? NANOARROW_TYPE_INT64
                                : arrow_type(kind_);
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
  unit = type_.unit;
  timezone = type_.timezone;
}

// Appends a value that is not NULL to the array of the decided kind,
// converted as the class comment describes
void SqliteArrowColumn::append_value(const int column_type) {
  switch (kind) {
  case AK_INT64:
    if (fixed) {
      append_integer(column_type);
    } else {
      append_int64(column_type);
    }
    break;

  case AK_BOOL:
  case AK_INT8:
  case AK_INT16:
  case AK_INT32:
  case AK_UINT8:
  case AK_UINT16:
  case AK_UINT32:
  case AK_UINT64:
    append_integer(column_type);
    break;

  case AK_FLOAT:
    append_float(column_type);
    break;

  case AK_DOUBLE:
    // Integers become the nearest double, text and blobs their leading real
    if (column_type == SQLITE_INTEGER) {
      const int64_t value = sqlite3_column_int64(stmt, j);
      if (!double_holds(value)) {
        coercions.record(CK_ROUNDED, column_type);
      }
      append_double(static_cast<double>(value));
    } else {
      if (column_type != SQLITE_FLOAT) {
        coercions.record(CK_CONVERTED, column_type);
      }
      append_double(value_real(column_type));
    }
    break;

  case AK_STRING:
  case AK_BINARY:
  case AK_LARGE_STRING:
  case AK_LARGE_BINARY:
    append_bytes(column_type);
    break;

  case AK_DATE32:
  case AK_DATE64:
    append_date(column_type);
    break;

  case AK_TIME32:
  case AK_TIME64:
  case AK_TIMESTAMP:
  case AK_DURATION:
    append_time(column_type);
    break;

  case AK_NA:
    coercions.record(CK_NULL_TYPE, column_type);
    append_null();
    break;

  case AK_UNDECIDED:
    throw std::runtime_error("Internal error: Arrow type not decided.");
  }
}

// Appends a value to an int64 column of the first chunk,
// whose type is still open: a real widens it to double.
// A fixed int64 column appends with append_integer().
void SqliteArrowColumn::append_int64(const int column_type) {
  if (column_type == SQLITE_FLOAT) {
    promote_to_double();
    append_double(sqlite3_column_double(stmt, j));
    return;
  }

  const int64_t value = sqlite3_column_int64(stmt, j);
  bool fits = true;
  if (column_type != SQLITE_INTEGER) {
    fits = leading_integer_fits(value);
    // Counted once the type is final, see finish()
    open_texts.record(fits ? CK_CONVERTED : CK_OUT_OF_RANGE, column_type);
    // The reading as a real, for a real that may widen the column later
    // in this chunk, where it differs from the reading as an integer,
    // or where the widening would count the integer as rounded
    const double real = value_real(column_type);
    const double integer = static_cast<double>(value);
    if (!fits || !double_holds(value) ||
        std::memcmp(&real, &integer, sizeof(double)) != 0) {
      text_reals.push_back(std::make_pair(array->length, real));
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

// Whether the data of the chunk can take the bytes of the current value
// within `max_bytes`, for a utf8 or binary column, also one that the value
// would decide.
// The bytes are read here and kept for append().
// Toward the data of the chunk, only what append() adds counts:
// nothing for NULL, and nothing for text or a blob that a utf8 column makes
// NULL as not valid UTF-8.
// Text or a blob whose bytes alone exceed `max_bytes` never fits,
// valid UTF-8 or not, also in a column of the null type,
// which a first chunk that ended before it may have fixed:
// the value fails in the chunk that it starts rather than becoming NULL.
// The other columns read text and blobs as numbers, dates or times,
// and take every value.
// Reading numbers as text doesn't change their storage class,
// and reading a blob doesn't convert it,
// so a row that the chunk doesn't take reads alike in the next one.
bool SqliteArrowColumn::fits(const int64_t max_bytes) {
  // append() of this row reads the bytes itself unless read_bytes() runs below
  bytes_read = false;
  const int column_type = sqlite3_column_type(stmt, j);
  if (column_type == SQLITE_NULL) {
    return true;
  }
  const bool text_or_blob =
    column_type == SQLITE_TEXT || column_type == SQLITE_BLOB;

  if (kind == AK_NA) {
    if (!text_or_blob) {
      return true;
    }
    // The size needs no conversion in a UTF-8 database, and no copy
    value_size = sqlite3_column_bytes(stmt, j);
    return value_size <= max_bytes;
  }

  const ARROW_KIND bytes_kind = kind != AK_UNDECIDED         ? kind
                                : column_type == SQLITE_TEXT ? AK_STRING
                                : column_type == SQLITE_BLOB ? AK_BINARY
                                                             : AK_UNDECIDED;
  // Also large_utf8 and large_binary, which append() reads
  if (bytes_kind != AK_STRING && bytes_kind != AK_BINARY) {
    return true;
  }

  read_bytes(column_type, bytes_kind);
  value_size = bytes.size_bytes;
  if (value_size > max_bytes) {
    return false;
  }
  // The data of the chunk so far, none while the column is undecided
  const int64_t data_bytes =
    kind == AK_UNDECIDED ? 0 : ArrowArrayBuffer(array.get(), 2)->size_bytes;
  return !bytes_valid || value_size <= max_bytes - data_bytes;
}

void SqliteArrowColumn::stop_too_long(const int64_t max_bytes) const {
  throw std::runtime_error(
    "Column `" + name + "`: a value of " + std::to_string(value_size) +
    " bytes exceeds the limit of " + std::to_string(max_bytes) +
    " bytes per column of an Arrow chunk."
  );
}

// Reads the bytes of the current value for a column of `bytes_kind`,
// a utf8 or binary column.
// A blob keeps its bytes, also in a utf8 column;
// text and numbers are read as UTF-8 text, also in a binary column,
// as dbFetch() reads them.
// In a utf8 column, text or a blob that isn't valid UTF-8 or holds a NUL byte
// is NULL; numbers render as ASCII.
void SqliteArrowColumn::read_bytes(
  const int column_type,
  const ARROW_KIND bytes_kind
) {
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

  bytes_valid = !is_utf8_kind(bytes_kind) ||
                (column_type != SQLITE_TEXT && column_type != SQLITE_BLOB) ||
                rsqlite_is_utf8_string(
                  bytes.data.as_char,
                  static_cast<size_t>(bytes.size_bytes)
                );
  bytes_read = true;
}

// Appends the bytes of a value to a utf8 or binary column,
// as read_bytes() reads them, within the limit that fits() has checked
void SqliteArrowColumn::append_bytes(const int column_type) {
  if (!bytes_read) {
    read_bytes(column_type, kind);
  }

  if (!bytes_valid) {
    coercions.record(CK_INVALID_UTF8, column_type);
    append_null();
    return;
  }
  // With bigint = "character", an integer in a utf8 column isn't counted:
  // settle_integers() makes utf8 columns of integers then,
  // and a later chunk can't tell them from columns of text
  const bool digits = integers == AI_CHARACTER && kind == AK_STRING &&
                      column_type == SQLITE_INTEGER;
  if (column_type != (is_utf8_kind(kind) ? SQLITE_TEXT : SQLITE_BLOB) &&
      !digits) {
    coercions.record(CK_CONVERTED, column_type);
  }
  check_arrow(
    ArrowArrayAppendBytes(array.get(), bytes),
    "Can't append to Arrow array"
  );
}

// Appends the days since 1970-01-01 of a value, as dbFetch() reads a date:
// text as SqliteColumnDataSource::parse_date() parses it,
// and a number as a count of days, truncated toward zero.
// dbFetch() reads that count in 32 bits, which wraps beyond them,
// so here it is read in full and NULL beyond the range of the type:
// the days of date32, or the whole days whose milliseconds date64 holds.
// A blob is NULL, as dbFetch() doesn't convert it.
void SqliteArrowColumn::append_date(const int column_type) {
  static const int64_t day_millis = 86400000;
  // Exact as doubles
  const int64_t max_days =
    kind == AK_DATE64 ? INT64_MAX / day_millis : INT32_MAX;
  const int64_t min_days = kind == AK_DATE64 ? -max_days : INT32_MIN;

  int64_t days = 0;
  bool ok = false;
  if (column_type == SQLITE_INTEGER) {
    days = sqlite3_column_int64(stmt, j);
    ok = days >= min_days && days <= max_days;
  } else if (column_type == SQLITE_FLOAT) {
    const double real = std::trunc(sqlite3_column_double(stmt, j));
    // False for an infinity
    ok = real >= static_cast<double>(min_days) &&
         real <= static_cast<double>(max_days);
    if (ok) {
      days = static_cast<int64_t>(real);
    }
  } else if (column_type == SQLITE_TEXT) {
    // The years 1400 to 9999, well within date32
    ok = SqliteColumnDataSource::parse_date(value_text(), days);
  }

  if (!ok) {
    // Numbers fail by their range, text and blobs by their parsing
    coercions.record(
      (column_type == SQLITE_INTEGER || column_type == SQLITE_FLOAT)
        ? CK_OUT_OF_RANGE
        : CK_UNPARSABLE,
      column_type
    );
    append_null();
    return;
  }
  check_arrow(
    ArrowArrayAppendInt(
      array.get(),
      kind == AK_DATE64 ? days * day_millis : days
    ),
    "Can't append to Arrow array"
  );
}

// The units of `seconds`, `per_second` of them in a second,
// rounded to the one nearest to the value that the double holds,
// halves to even, and in `inexact` whether that rounding changed the value.
// False beyond the range of int64 in these units, and for its smallest value,
// which bit64 reads as NA, as for an integer.
static bool seconds_to_units(
  const double seconds,
  const int64_t per_second,
  int64_t& units,
  bool& inexact
) {
  // The whole seconds and their fraction, both exact
  double whole;
  const double fraction = std::modf(seconds, &whole);
  // False for an infinity, whose cast would be undefined
  if (!(whole > -9223372036854775808.0 && whole < 9223372036854775808.0)) {
    return false;
  }
  const int64_t whole_seconds = static_cast<int64_t>(whole);
  if (whole_seconds < -(INT64_MAX / per_second) ||
      whole_seconds > INT64_MAX / per_second) {
    return false;
  }
  const int64_t base = whole_seconds * per_second;

  double rounded;
  if (per_second == 1) {
    // Halves to even need the parity of the whole seconds,
    // and the fraction is exact
    rounded = std::nearbyint(seconds) - whole;
    inexact = fraction != 0;
  } else {
    // The other units are an even number in a second,
    // so rounding the fraction to even rounds the sum to even.
    // The fraction in units is rounded to a double first,
    // and the fused multiply-add gives the error of that rounding exactly.
    // That rounding misleads only where it gives a half that the value isn't:
    // 2.5e-6 holds a little more than 2.5 microseconds and becomes 3,
    // where CPython's datetime.fromtimestamp() takes the half and gives 2.
    // Rounding the seconds times 1e6 would round twice too,
    // and miss the nearest microsecond of one present-day timestamp in eight.
    const double unit_fraction = static_cast<double>(per_second);
    const double scaled = fraction * unit_fraction;
    const double error = std::fma(fraction, unit_fraction, -scaled);
    rounded = std::nearbyint(scaled);
    if (std::fabs(scaled - rounded) == 0.5 && error != 0) {
      rounded = std::floor(scaled) + (error > 0 ? 1 : 0);
    }
    inexact = rounded != scaled || error != 0;
  }
  // At most a second, with the sign of the seconds
  const int64_t part = static_cast<int64_t>(rounded);
  if (part >= 0 ? base > INT64_MAX - part : base < -INT64_MAX - part) {
    return false;
  }
  units = base + part;
  return true;
}

static bool is_digit(const char c) {
  return c >= '0' && c <= '9';
}

// The nanoseconds that the digits of the seconds of `text` give
// beyond its microseconds, which the parsers drop:
// its seventh to ninth digit after the decimal point, 0 without them.
// The fraction follows the seconds, digits after a colon,
// as the parsers read it.
static int64_t nanos_beyond_micros(const char* text) {
  for (const char* p = text; *p != '\0'; ++p) {
    if (*p != '.') {
      continue;
    }
    const char* seconds = p;
    while (seconds > text && is_digit(seconds[-1])) {
      --seconds;
    }
    if (seconds == p || seconds == text || seconds[-1] != ':') {
      continue;
    }
    int64_t nanos = 0;
    int digits = 0;
    for (const char* d = p + 1; digits < 9 && is_digit(*d); ++d) {
      if (digits++ >= 6) {
        nanos = nanos * 10 + (*d - '0');
      }
    }
    for (; digits < 9; ++digits) {
      nanos *= 10;
    }
    return nanos;
  }
  return 0;
}

// `scaled` times `factor` plus `extra`, of a smaller magnitude than `factor`,
// in `out`.
// False beyond the range of int64, and for its smallest value,
// which bit64 reads as NA.
static bool scale_add(
  int64_t scaled,
  const int64_t factor,
  int64_t extra,
  int64_t& out
) {
  // With the same signs, the product overflows only where the sum does,
  // as for the nanoseconds of a timestamp shortly after the smallest one
  if (scaled < 0 && extra > 0) {
    ++scaled;
    extra -= factor;
  } else if (scaled > 0 && extra < 0) {
    --scaled;
    extra += factor;
  }
  if (scaled < -(INT64_MAX / factor) || scaled > INT64_MAX / factor) {
    return false;
  }
  const int64_t product = scaled * factor;
  if (extra >= 0 ? product > INT64_MAX - extra : product < -INT64_MAX - extra) {
    return false;
  }
  out = product + extra;
  return true;
}

// Whether `text` starts with a minus sign after spaces,
// as a negative duration does
static bool starts_negative(const char* text) {
  while (*text == ' ' || (*text >= '\t' && *text <= '\r')) {
    ++text;
  }
  return *text == '-';
}

// Appends a time of day since midnight, a timestamp since
// 1970-01-01 00:00:00 UTC, or a duration, in the unit of the column,
// as dbFetch() reads the seconds of a TIME or a DATETIME column:
// text as SqliteColumnDataSource::parse_time() or parse_datetime_local()
// parses it, with its UTC offset applied in whole seconds,
// and a number as seconds.
// A time or a duration with an offset is a time of day in UTC,
// as in SQLite's `time()` and dbFetch();
// without one, a duration is signed and may exceed a day, as written.
// A timestamp without a time zone holds the wall-clock time in UTC,
// as SQLite's `datetime()` renders it; the time zone of a timestamp
// is only its metadata, and doesn't change its value.
// The fraction of a real is rounded to the nearest unit,
// see seconds_to_units(); digits of text that the unit doesn't hold
// are dropped as written: a timestamp or a time of day keeps the whole
// units before them, a duration is truncated toward zero.
// Text keeps nine digits of the fraction for nanoseconds.
// Seconds and milliseconds count the fractions that they round or drop,
// as dbFetch() keeps them;
// microseconds and nanoseconds don't count them, as dbFetch() keeps none
// beyond microseconds.
// A blob is NULL, as dbFetch() doesn't convert it,
// and so is a value beyond the range of int64 in the unit,
// and a time outside the day that a time of day holds,
// which dbFetch() keeps as a duration.
// A real time is checked against the day before rounding:
// rounding neither takes a time out of the day nor brings one in,
// so -1e-7 is NULL as -0.1 is,
// and 86399.9999996 stops at the last unit of the day.
void SqliteArrowColumn::append_time(const int column_type) {
  static const int64_t day_micros = INT64_C(86400000000);
  const int64_t per_second = units_per_second(unit);
  const int64_t day = 86400 * per_second;
  const bool time_of_day = is_time_of_day_kind(kind);

  int64_t value = 0;
  bool ok = false;
  // False for text that doesn't parse and for a blob
  bool parsed = true;
  // Whether a real lost a fraction to the unit, or text digits
  bool rounded = false;
  bool truncated = false;
  if (column_type == SQLITE_INTEGER) {
    const int64_t seconds = sqlite3_column_int64(stmt, j);
    ok =
      seconds >= -(INT64_MAX / per_second) && seconds <= INT64_MAX / per_second;
    if (ok) {
      value = seconds * per_second;
    }
  } else if (column_type == SQLITE_FLOAT) {
    const double seconds = sqlite3_column_double(stmt, j);
    ok = (!time_of_day || (seconds >= 0 && seconds < 86400)) &&
         seconds_to_units(seconds, per_second, value, rounded);
    if (time_of_day && value == day) {
      value = day - 1;
    }
  } else if (column_type == SQLITE_TEXT) {
    const char* text = value_text();
    SqliteColumnDataSource::ParsedTime parsed_time;
    ok = (kind == AK_TIMESTAMP)
           ? SqliteColumnDataSource::parse_datetime_local(text, parsed_time)
           : SqliteColumnDataSource::parse_time(text, parsed_time);
    parsed = ok;
    if (ok) {
      // A timestamp of the years 1400 to 9999 and a time of day with an offset
      // of at most 14 hours stay far from the limits of int64 microseconds
      int64_t micros = parsed_time.micros;
      // The fraction of a timestamp counts up from its whole seconds,
      // that of a negative duration down
      int64_t nanos = nanos_beyond_micros(text);
      if (kind != AK_TIMESTAMP && starts_negative(text)) {
        nanos = -nanos;
      }
      // parse_time() allows a time with an offset up to 24:00:00 in
      // microseconds, as SQLite's `time()` does; the full precision counts,
      // so that 24:00:00.0000005 fails as 24:00:00.000001 does
      if (parsed_time.has_offset && kind != AK_TIMESTAMP &&
          micros == day_micros && nanos != 0) {
        ok = false;
        parsed = false;
      } else if (parsed_time.has_offset) {
        // A time east of UTC is ahead of it
        micros -= static_cast<int64_t>(parsed_time.offset_secs) * 1000000;
        if (kind != AK_TIMESTAMP) {
          micros %= day_micros;
          if (micros < 0) {
            micros += day_micros;
          }
        }
      }

      if (!ok) {
        // Not parsed, see above
      } else if (unit == AU_NANO) {
        ok = scale_add(micros, 1000, nanos, value);
      } else {
        const int64_t micros_per_unit = 1000000 / per_second;
        value = micros / micros_per_unit;
        const int64_t rest = micros % micros_per_unit;
        if (rest < 0 && kind != AK_DURATION) {
          --value;
        }
        truncated = rest != 0 || nanos != 0;
      }
    }
  } else {
    parsed = false;
  }

  if (time_of_day) {
    ok = ok && value >= 0 && value < day;
  }
  if (!ok) {
    coercions.record(parsed ? CK_OUT_OF_RANGE : CK_UNPARSABLE, column_type);
    append_null();
    return;
  }
  if (per_second < 1000000) {
    if (rounded) {
      coercions.record(CK_ROUNDED, column_type);
    } else if (truncated) {
      coercions.record(CK_TRUNCATED, column_type);
    }
  }
  check_arrow(
    ArrowArrayAppendInt(array.get(), value),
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

// The smallest and the largest value of an integer kind,
// bool as the integers 0 and 1
static void integer_range(const ARROW_KIND kind, int64_t& min, uint64_t& max) {
  switch (kind) {
  case AK_BOOL:
    min = 0;
    max = 1;
    return;
  case AK_INT8:
    min = INT8_MIN;
    max = INT8_MAX;
    return;
  case AK_INT16:
    min = INT16_MIN;
    max = INT16_MAX;
    return;
  case AK_INT32:
    min = INT32_MIN;
    max = INT32_MAX;
    return;
  case AK_INT64:
    min = INT64_MIN;
    max = INT64_MAX;
    return;
  case AK_UINT8:
    min = 0;
    max = UINT8_MAX;
    return;
  case AK_UINT16:
    min = 0;
    max = UINT16_MAX;
    return;
  case AK_UINT32:
    min = 0;
    max = UINT32_MAX;
    return;
  case AK_UINT64:
    min = 0;
    max = UINT64_MAX;
    return;
  default:
    throw std::runtime_error("Internal error: not an integer Arrow type.");
  }
}

// The magnitude of the integer at the start of `size` bytes of `text`,
// and its sign, read as SQLite reads text into an integer:
// after spaces and a sign, the digits up to the first other character.
// False if the magnitude is beyond the 2^64 - 1 of uint64.
static bool leading_magnitude(
  const char* text,
  const int size,
  bool& negative,
  uint64_t& magnitude
) {
  const char* end = text + size;
  while (text < end && (*text == ' ' || (*text >= '\t' && *text <= '\r'))) {
    ++text;
  }
  negative = false;
  if (text < end && (*text == '-' || *text == '+')) {
    negative = (*text == '-');
    ++text;
  }
  magnitude = 0;
  for (; text < end && *text >= '0' && *text <= '9'; ++text) {
    const unsigned digit = static_cast<unsigned>(*text - '0');
    if (magnitude > (UINT64_MAX - digit) / 10) {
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
  bool negative;
  uint64_t magnitude;
  return leading_magnitude(
           value_text(),
           sqlite3_column_bytes(stmt, j),
           negative,
           magnitude
         ) &&
         magnitude <= (negative ? UINT64_C(9223372036854775808)
                                : static_cast<uint64_t>(INT64_MAX));
}

// Appends a value that is not NULL to a column of a fixed integer kind,
// int64 included, or bool, which holds the integers 0 and 1 as false and true:
// - an integer as it is;
// - a real truncated toward zero as SQLite does it, also into bool;
// - text and blobs as their leading integer, as for CAST(),
//   read in full where SQLite would saturate it,
//   so that uint64 takes text beyond 2^63 - 1.
// A value beyond the range of the kind is NULL,
// a negative one in an unsigned column too.
void SqliteArrowColumn::append_integer(const int column_type) {
  int64_t min;
  uint64_t max;
  integer_range(kind, min, max);

  // The value in the bits of a uint64 where `negative` is false,
  // of an int64 otherwise
  uint64_t bits = 0;
  bool negative = false;
  bool fits = false;
  bool truncated = false;
  if (column_type == SQLITE_FLOAT) {
    const double real = sqlite3_column_double(stmt, j);
    const double whole = std::trunc(real);
    // Casting a value beyond the range, an infinity included, is undefined.
    // max + 1 is a power of two, exact as a double:
    // half of it is computed first, so that it doesn't overflow
    const double end = static_cast<double>(max / 2 + 1) * 2.0;
    fits = whole >= static_cast<double>(min) && whole < end;
    if (fits) {
      negative = whole < 0;
      bits = negative ? static_cast<uint64_t>(static_cast<int64_t>(whole))
                      : static_cast<uint64_t>(whole);
      truncated = whole != real;
    }
  } else {
    const int64_t value = sqlite3_column_int64(stmt, j);
    negative = value < 0;
    bits = static_cast<uint64_t>(value);
    fits = true;
    if (column_type != SQLITE_INTEGER &&
        (value == INT64_MAX || value == INT64_MIN)) {
      // SQLite saturates the leading integer, read in the encoding
      // of the database
      uint64_t magnitude;
      fits = leading_magnitude(
        value_text(),
        sqlite3_column_bytes(stmt, j),
        negative,
        magnitude
      );
      if (negative) {
        // -2^63 at most
        fits = fits && magnitude <= UINT64_C(9223372036854775808);
      } else {
        bits = magnitude;
      }
    }
  }
  if (fits) {
    fits = negative ? static_cast<int64_t>(bits) >= min : bits <= max;
  }

  if (!fits) {
    coercions.record(CK_OUT_OF_RANGE, column_type);
    append_null();
    return;
  }
  if (truncated) {
    coercions.record(CK_TRUNCATED, column_type);
  } else if (column_type != SQLITE_INTEGER && column_type != SQLITE_FLOAT) {
    coercions.record(CK_CONVERTED, column_type);
  }
  check_arrow(
    negative ? ArrowArrayAppendInt(array.get(), static_cast<int64_t>(bits))
             : ArrowArrayAppendUInt(array.get(), bits),
    "Can't append to Arrow array"
  );
}

// Appends a value that is not NULL to a float column:
// an integer as the nearest float, exact up to 2^24 in magnitude,
// and a real, text and blobs as the nearest float to their real,
// read as for a double column.
// A real beyond the range of float is NULL, an infinity keeps its sign.
void SqliteArrowColumn::append_float(const int column_type) {
  if (column_type == SQLITE_INTEGER) {
    const int64_t value = sqlite3_column_int64(stmt, j);
    if (!float_holds(value)) {
      coercions.record(CK_ROUNDED, column_type);
    }
    append_double(static_cast<float>(value));
    return;
  }

  const double real = value_real(column_type);
  // 2^128 - 2^103, halfway between the largest float and 2^128:
  // a real of this magnitude or more rounds to an infinity
  const double limit = 340282356779733661637539395458142568448.0;
  if (std::isfinite(real) && !(std::fabs(real) < limit)) {
    coercions.record(CK_OUT_OF_RANGE, column_type);
    append_null();
    return;
  }
  if (column_type != SQLITE_FLOAT) {
    coercions.record(CK_CONVERTED, column_type);
  }
  // Converting a double to float beyond FLT_MAX is undefined:
  // the reals between FLT_MAX and the limit round to it
  append_double(
    std::fabs(real) > FLT_MAX && std::isfinite(real)
      ? std::copysign(FLT_MAX, real)
      : static_cast<float>(real)
  );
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
// That code is cleared first: sqlite3_exec() with empty SQL resets it to
// SQLITE_OK without allocating or touching the statement.
double SqliteArrowColumn::value_real(const int column_type) const {
  if (column_type != SQLITE_TEXT && column_type != SQLITE_BLOB) {
    return sqlite3_column_double(stmt, j);
  }

  sqlite3* conn = sqlite3_db_handle(stmt);
  if (sqlite3_errcode(conn) == SQLITE_NOMEM) {
    sqlite3_exec(conn, "", NULL, NULL, NULL);
  }
  const double real = sqlite3_column_double(stmt, j);
  if (sqlite3_errcode(conn) == SQLITE_NOMEM) {
    stop_out_of_memory();
  }
  return real;
}

// Rebuilds the int64 array of the chunk so far as a double array,
// with the nearest double of each integer,
// and the reading as a real of text and blobs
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
      // Integers, and text and blobs whose integer is exact as a double:
      // only an integer can be rounded
      if (!double_holds(values[i])) {
        coercions.record(CK_ROUNDED, SQLITE_INTEGER);
      }
      append_double(static_cast<double>(values[i]));
    }
  }
  // Read only while the type is int64;
  // text and blobs are reals now, also those whose integer would saturate
  std::vector<std::pair<int64_t, double> >().swap(text_reals);
  coercions.add_as(open_texts, CK_CONVERTED);
  open_texts.clear();
}

// Settles the type of an int64 column at the end of the first chunk
// of an execution as dbFetch() types a column of integers,
// for the fetches of DBI's Arrow methods, see ARROW_INTEGERS:
// int32 if every value of the chunk fits into 32 bits, as dbFetch()
// returns an R integer then, whatever the `bigint` of the connection.
// Otherwise by `bigint`: int64 for "integer64", the default;
// int32 for "integer", with NULL for the values beyond its range,
// counted as out of range, where dbFetch() gives NA;
// double for "numeric", see promote_to_double();
// and utf8 for "character", with the decimal digits of each integer.
// Text and blobs are their leading integers by then, see append_int64().
// The later chunks keep the type, see append_value(): an int32 column
// takes an integer beyond its range as NULL, counted as out of range,
// where dbFetch() would read the rows of a later fetch as integer64.
void SqliteArrowColumn::settle_integers() {
  const int64_t n = array->length;
  const int64_t* values =
    reinterpret_cast<const int64_t*>(ArrowArrayBuffer(array.get(), 1)->data);
  const struct ArrowBitmap* validity = ArrowArrayValidityBitmap(array.get());
  const bool has_nulls = validity->buffer.size_bytes > 0;
  bool fits = true;
  for (int64_t i = 0; i < n && fits; ++i) {
    if (!has_nulls || ArrowBitGet(validity->buffer.data, i)) {
      fits = values[i] >= INT32_MIN && values[i] <= INT32_MAX;
    }
  }

  ARROW_KIND target = AK_INT32;
  if (!fits) {
    switch (integers) {
    case AI_INTEGER:
      break;
    case AI_NUMERIC:
      promote_to_double();
      return;
    case AI_CHARACTER:
      target = AK_STRING;
      break;
    case AI_INT64:
    case AI_INTEGER64:
    default:
      return;
    }
  }

  if (target == AK_STRING) {
    // Text and blobs read as their leading integers,
    // whose digits the column holds now
    digit_texts.add(open_texts);
    open_texts.clear();
  }
  nanoarrow::UniqueArray ints;
  array.move(ints.get());
  values =
    reinterpret_cast<const int64_t*>(ArrowArrayBuffer(ints.get(), 1)->data);
  validity = ArrowArrayValidityBitmap(ints.get());
  start(target);
  check_arrow(ArrowArrayReserve(array.get(), n), "Can't allocate Arrow array");
  for (int64_t i = 0; i < n; ++i) {
    if (has_nulls && !ArrowBitGet(validity->buffer.data, i)) {
      append_null();
    } else if (target == AK_STRING) {
      const std::string digits = std::to_string(values[i]);
      struct ArrowStringView view;
      view.data = digits.data();
      view.size_bytes = static_cast<int64_t>(digits.size());
      check_arrow(
        ArrowArrayAppendString(array.get(), view),
        "Can't append to Arrow array"
      );
    } else if (values[i] < INT32_MIN || values[i] > INT32_MAX) {
      coercions.record(CK_OUT_OF_RANGE, SQLITE_INTEGER);
      append_null();
    } else {
      check_arrow(
        ArrowArrayAppendInt(array.get(), values[i]),
        "Can't append to Arrow array"
      );
    }
  }
}

// The Arrow type as the warnings about the values name it,
// with the unit and the time zone, if any, in brackets
std::string SqliteArrowColumn::type_name() const {
  switch (kind) {
  case AK_NA:
    return "null";
  case AK_BOOL:
    return "bool";
  case AK_INT8:
    return "int8";
  case AK_INT16:
    return "int16";
  case AK_INT32:
    return "int32";
  case AK_INT64:
    return "int64";
  case AK_UINT8:
    return "uint8";
  case AK_UINT16:
    return "uint16";
  case AK_UINT32:
    return "uint32";
  case AK_UINT64:
    return "uint64";
  case AK_FLOAT:
    return "float";
  case AK_DOUBLE:
    return "double";
  case AK_STRING:
    return "utf8";
  case AK_BINARY:
    return "binary";
  case AK_LARGE_STRING:
    return "large_utf8";
  case AK_LARGE_BINARY:
    return "large_binary";
  case AK_DATE32:
    return "date32";
  case AK_DATE64:
    return "date64";
  case AK_TIME32:
    return std::string("time32[") + unit_name(unit) + "]";
  case AK_TIME64:
    return std::string("time64[") + unit_name(unit) + "]";
  case AK_TIMESTAMP:
    return std::string("timestamp[") + unit_name(unit) +
           (timezone.empty() ? "" : ", " + timezone) + "]";
  case AK_DURATION:
    return std::string("duration[") + unit_name(unit) + "]";
  case AK_UNDECIDED:
  default:
    throw std::runtime_error("Internal error: Arrow type not decided.");
  }
}

void SqliteArrowColumn::stop_out_of_memory() const {
  throw std::runtime_error(
    "Column `" + name + "`: out of memory while reading a value."
  );
}
