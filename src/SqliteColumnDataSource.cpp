#include "pch.h"
#include "SqliteColumnDataSource.h"
#include "integer64.h"
#include "affinity.h"
#include "utf8.h"
#include <boost/limits.hpp>
#include <boost/date_time/gregorian/gregorian.hpp>
#include <boost/date_time/posix_time/posix_time.hpp>
#include <boost/algorithm/string/predicate.hpp>
#include <cmath>
#include <stdexcept>
#include <string>

namespace {

bool is_ascii_digit(char c) {
  return c >= '0' && c <= '9';
}

bool is_ascii_space(char c) {
  return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f' ||
         c == '\v';
}

// Splits a trailing UTC offset off a time or timestamp,
// in the forms SQLite's date and time functions accept:
// `Z`, or a sign, two digits for hours up to 14, a colon and two digits for
// minutes, optionally surrounded by whitespace. Returns the text before the
// offset, and stores whether there is one and its value in seconds east of UTC.
// Anything else after the time that starts with a sign or `Z` throws,
// because boost would read it as part of the time.
std::string split_utc_offset(
  const char* str,
  bool& has_offset,
  int& offset_secs
) {
  std::string text(str);
  has_offset = false;
  offset_secs = 0;

  // The offset can only follow the time,
  // so it is looked for after the first colon.
  const std::string::size_type colon = text.find(':');
  if (colon == std::string::npos) {
    return text;
  }
  const std::string::size_type pos = text.find_first_of("+-Zz", colon);
  if (pos == std::string::npos) {
    return text;
  }

  std::string::size_type end = pos + 1;
  const char sign = text[pos];
  if (sign == '+' || sign == '-') {
    if (text.size() < pos + 6 || !is_ascii_digit(text[pos + 1]) ||
        !is_ascii_digit(text[pos + 2]) || text[pos + 3] != ':' ||
        !is_ascii_digit(text[pos + 4]) || !is_ascii_digit(text[pos + 5])) {
      throw std::invalid_argument("Invalid UTC offset");
    }
    const int hours = (text[pos + 1] - '0') * 10 + (text[pos + 2] - '0');
    const int minutes = (text[pos + 4] - '0') * 10 + (text[pos + 5] - '0');
    if (hours > 14 || minutes > 59) {
      throw std::invalid_argument("Invalid UTC offset");
    }
    offset_secs = (sign == '-' ? -1 : 1) * (hours * 3600 + minutes * 60);
    end = pos + 6;
  }

  for (; end < text.size(); ++end) {
    if (!is_ascii_space(text[end])) {
      throw std::invalid_argument("Invalid UTC offset");
    }
  }

  has_offset = true;
  std::string::size_type value_end = pos;
  while (value_end > 0 && is_ascii_space(text[value_end - 1])) {
    --value_end;
  }
  return text.substr(0, value_end);
}

// Throws unless a time with an offset is a time of day
// in the form SQLite's `time()` accepts: `HH:MM`, `HH:MM:SS` or `HH:MM:SS.SSS`,
// with hours up to 24 and minutes and seconds up to 59.
// Boost reads any duration, such as `25:00:00` or `12:60:00`.
void check_time_of_day(const std::string& text) {
  const std::string::size_type n = text.size();
  bool valid = n >= 5 && is_ascii_digit(text[0]) && is_ascii_digit(text[1]) &&
               text[2] == ':' && is_ascii_digit(text[3]) &&
               is_ascii_digit(text[4]) &&
               (text[0] - '0') * 10 + (text[1] - '0') <= 24 && text[3] <= '5';
  if (valid && n > 5) {
    valid = n >= 8 && text[5] == ':' && is_ascii_digit(text[6]) &&
            is_ascii_digit(text[7]) && text[6] <= '5';
    if (valid && n > 8) {
      valid = n >= 10 && text[8] == '.';
      for (std::string::size_type i = 9; valid && i < n; ++i) {
        valid = is_ascii_digit(text[i]);
      }
    }
  }
  if (!valid) {
    throw std::invalid_argument("Invalid time of day");
  }
}

const char* const unknown_format_warning =
  "Unknown string format, NA is returned.";
const char* const blob_warning = "Cannot convert blob, NA is returned.";

}  // namespace

SqliteColumnDataSource::SqliteColumnDataSource(
  sqlite3_stmt* stmt_,
  const int j_,
  bool with_alt_types_,
  bool check_utf8_,
  FetchWarnings* value_warnings_
)
    : DbColumnDataSource(j_),
      stmt(stmt_),
      with_alt_types(with_alt_types_),
      check_utf8(check_utf8_),
      n_invalid_strings(0),
      value_warnings(value_warnings_) {}

DATA_TYPE SqliteColumnDataSource::get_data_type() const {
  if (with_alt_types) {
    DATA_TYPE decl_dt = get_decl_data_type();
    if (decl_dt == DT_DATE || decl_dt == DT_DATETIME || decl_dt == DT_TIME) {
      return decl_dt;
    }
  }

  const int field_type = get_column_type();
  switch (field_type) {
  case SQLITE_INTEGER:
    {
      int64_t ret = sqlite3_column_int64(get_stmt(), get_j());
      if (needs_64_bit(ret)) {
        return DT_INT64;
      } else {
        return DT_INT;
      }
    }

  case SQLITE_FLOAT:
    return DT_REAL;

  case SQLITE_TEXT:
    return DT_STRING;

  case SQLITE_BLOB:
    // List of raw vectors
    return DT_BLOB;

  case SQLITE_NULL:
  default:
    return DT_UNKNOWN;
  }
}

DATA_TYPE SqliteColumnDataSource::get_decl_data_type() const {
  return datatype_from_decltype(
    sqlite3_column_decltype(get_stmt(), get_j()),
    with_alt_types
  );
}

bool SqliteColumnDataSource::is_null() const {
  return get_column_type() == SQLITE_NULL;
}

int SqliteColumnDataSource::fetch_bool() const {
  // No such data type
  return 0;
}

int SqliteColumnDataSource::fetch_int() const {
  return sqlite3_column_int(get_stmt(), get_j());
}

int64_t SqliteColumnDataSource::fetch_int64() const {
  return sqlite3_column_int64(get_stmt(), get_j());
}

double SqliteColumnDataSource::fetch_real() const {
  return sqlite3_column_double(get_stmt(), get_j());
}

SEXP SqliteColumnDataSource::fetch_string() const {
  if (check_utf8) {
    const int field_type = get_column_type();
    if (field_type == SQLITE_TEXT || field_type == SQLITE_BLOB) {
      return fetch_checked_string(field_type);
    }
  }

  return Rf_mkCharCE(fetch_text(), CE_UTF8);
}

const char* SqliteColumnDataSource::fetch_text() const {
  const char* const text =
    reinterpret_cast<const char*>(sqlite3_column_text(get_stmt(), get_j()));
  check_out_of_memory(text);
  // NULL for a NULL value: read it as an empty string.
  return text == NULL ? "" : text;
}

void SqliteColumnDataSource::check_out_of_memory(const void* data) const {
  // sqlite3_column_text() and sqlite3_column_blob() return NULL
  // for a NULL value, for an empty blob, and when SQLite runs out of memory.
  // Only the last sets SQLITE_NOMEM, as the SQLite documentation describes.
  // The code may also be left over from an earlier out-of-memory error
  // on the connection,
  // so callers rule out an empty blob first, and a NULL value is checked here.
  if (data != NULL || get_column_type() == SQLITE_NULL) {
    return;
  }
  sqlite3* conn = sqlite3_db_handle(get_stmt());
  if (sqlite3_errcode(conn) == SQLITE_NOMEM) {
    cpp11::stop("Cannot read column %d: %s", get_j() + 1, sqlite3_errmsg(conn));
  }
}

SEXP SqliteColumnDataSource::fetch_checked_string(const int field_type) const {
  // A blob is read as bytes: sqlite3_column_text() would transcode it
  // in a UTF-16 database.
  const void* data;
  if (field_type == SQLITE_BLOB) {
    data = sqlite3_column_blob(get_stmt(), get_j());
    // An empty blob comes back as NULL,
    // and reading the size of a blob allocates nothing.
    if (data == NULL && sqlite3_column_bytes(get_stmt(), get_j()) == 0) {
      return R_BlankString;
    }
  } else {
    data = sqlite3_column_text(get_stmt(), get_j());
  }
  check_out_of_memory(data);
  if (data == NULL) {
    return R_BlankString;
  }

  // Called after sqlite3_column_blob() or sqlite3_column_text(),
  // as SQLite recommends
  const int size = sqlite3_column_bytes(get_stmt(), get_j());
  const char* const bytes = static_cast<const char*>(data);
  if (!rsqlite_is_utf8_string(bytes, static_cast<size_t>(size))) {
    ++n_invalid_strings;
    return NA_STRING;
  }
  return Rf_mkCharLenCE(bytes, size, CE_UTF8);
}

int64_t SqliteColumnDataSource::get_n_invalid_strings() const {
  return n_invalid_strings;
}

SEXP SqliteColumnDataSource::fetch_blob() const {
  // Keep sqlite3_column_bytes() before sqlite3_column_blob():
  // the out-of-memory check below relies on the size
  // being read before sqlite3_column_blob() tries to expand the value.
  int size = sqlite3_column_bytes(get_stmt(), get_j());
  const void* blob = sqlite3_column_blob(get_stmt(), get_j());

  // An empty blob may come back as a NULL pointer,
  // which must not reach memcpy().
  if (size == 0) {
    return Rf_allocVector(RAWSXP, 0);
  }
  // A NULL pointer with a nonzero size means that SQLite ran out of memory.
  if (blob == NULL) {
    cpp11::stop("Out of memory while fetching a blob of %d bytes.", size);
  }

  SEXP bytes = Rf_allocVector(RAWSXP, size);
  memcpy(RAW(bytes), blob, size);

  return bytes;
}

double SqliteColumnDataSource::fetch_date() const {
  int dt = get_column_type();

  if (dt == SQLITE_TEXT) {
    int64_t days;
    if (!parse_date(fetch_text(), days)) {
      add_fetch_warning(*value_warnings, unknown_format_warning);
      return NA_REAL;
    }
    return static_cast<double>(days);
  } else if (dt == SQLITE_BLOB) {
    add_fetch_warning(*value_warnings, blob_warning);
    return NA_REAL;
  } else {
    return static_cast<double>(sqlite3_column_int(get_stmt(), get_j()));
  }
}

double SqliteColumnDataSource::fetch_datetime_local() const {
  int dt = get_column_type();

  if (dt == SQLITE_TEXT) {
    ParsedTime dttm;
    if (!parse_datetime_local(fetch_text(), dttm)) {
      add_fetch_warning(*value_warnings, unknown_format_warning);
      return NA_REAL;
    }
    // A time east of UTC is ahead of it, as in SQLite's `datetime()`.
    return dttm.micros * 1e-6 - dttm.offset_secs;
  } else if (dt == SQLITE_BLOB) {
    add_fetch_warning(*value_warnings, blob_warning);
    return NA_REAL;
  } else {
    return sqlite3_column_double(get_stmt(), get_j());
  }
}

double SqliteColumnDataSource::fetch_datetime() const {
  // No such data type
  return 0.0;
}

double SqliteColumnDataSource::fetch_time() const {
  int dt = get_column_type();

  if (dt == SQLITE_TEXT) {
    ParsedTime tm;
    if (!parse_time(fetch_text(), tm)) {
      add_fetch_warning(*value_warnings, unknown_format_warning);
      return NA_REAL;
    }
    double secs = tm.micros * 1e-6;
    if (tm.has_offset) {
      // As in SQLite's `time()`, a time with an offset is a time of day in UTC.
      secs = std::fmod(secs - tm.offset_secs, 86400.0);
      if (secs < 0) {
        secs += 86400.0;
      }
    }
    return secs;
  } else if (dt == SQLITE_BLOB) {
    add_fetch_warning(*value_warnings, blob_warning);
    return NA_REAL;
  } else {
    return sqlite3_column_double(get_stmt(), get_j());
  }
}

bool SqliteColumnDataSource::parse_date(const char* text, int64_t& days) {
  namespace bg = boost::gregorian;

  try {
    bg::date parsed(bg::from_simple_string(text));
    days = (parsed - bg::date(1970, 1, 1)).days();
  } catch (...) {
    return false;
  }
  return true;
}

bool SqliteColumnDataSource::parse_datetime_local(
  const char* text,
  ParsedTime& dttm
) {
  namespace bp = boost::posix_time;
  namespace bg = boost::gregorian;
  namespace bd = boost::date_time;

  try {
    const std::string value =
      split_utc_offset(text, dttm.has_offset, dttm.offset_secs);
    bp::ptime parsed(bd::parse_delimited_time<bp::ptime>(value, ' '));
    dttm.micros = (parsed - bp::ptime(bg::date(1970, 1, 1), bp::seconds(0)))
                    .total_microseconds();
  } catch (...) {
    return false;
  }
  return true;
}

bool SqliteColumnDataSource::parse_time(const char* text, ParsedTime& tm) {
  namespace bp = boost::posix_time;

  try {
    const std::string value =
      split_utc_offset(text, tm.has_offset, tm.offset_secs);
    if (tm.has_offset) {
      check_time_of_day(value);
    }
    tm.micros = bp::duration_from_string(value).total_microseconds();
  } catch (...) {
    return false;
  }
  // As in SQLite's `time()`, hour 24 is allowed only for 24:00:00
  // in a time with an offset.
  return !tm.has_offset || tm.micros <= INT64_C(86400000000);
}

DATA_TYPE SqliteColumnDataSource::datatype_from_decltype(
  const char* decl_type,
  bool with_alt_types
) {
  if (decl_type == NULL) {
    return DT_BOOL;
  }

  if (with_alt_types) {
    if (boost::iequals(decl_type, "datetime") ||
        boost::iequals(decl_type, "timestamp")) {
      return DT_DATETIME;
    } else if (boost::iequals(decl_type, "date")) {
      return DT_DATE;
    } else if (boost::iequals(decl_type, "time")) {
      return DT_TIME;
    }
  }

  char affinity = sqlite3AffinityType(decl_type);

  switch (affinity) {
  case SQLITE_AFF_INTEGER:
    return DT_INT;

  case SQLITE_AFF_NUMERIC:
  case SQLITE_AFF_REAL:
    return DT_REAL;

  case SQLITE_AFF_TEXT:
    return DT_STRING;

  case SQLITE_AFF_BLOB:
    return DT_BLOB;
  }

  // Shouldn't occur
  return DT_BOOL;
}

sqlite3_stmt* SqliteColumnDataSource::get_stmt() const {
  return stmt;
}

int SqliteColumnDataSource::get_column_type() const {
  return sqlite3_column_type(get_stmt(), get_j());
}

bool SqliteColumnDataSource::needs_64_bit(const int64_t ret) {
  return ret < std::numeric_limits<int32_t>::min() ||
         ret > std::numeric_limits<int32_t>::max();
}
