#ifndef RSQLITE_SQLITEARROWKIND_H
#define RSQLITE_SQLITEARROWKIND_H

#include <stdexcept>
#include <string>

// The Arrow type of a result column, see SqliteArrowColumn.h.
// Apart from that header, so that SqliteResultImpl.h can keep the types
// that the first chunk of an execution fixes, or that a fetch requests,
// without compiling the nanoarrow headers.
// The first chunk decides only some of them, the others must be requested.
enum ARROW_KIND {
  AK_UNDECIDED,
  AK_NA,
  AK_BOOL,
  AK_INT8,
  AK_INT16,
  AK_INT32,
  AK_INT64,
  AK_UINT8,
  AK_UINT16,
  AK_UINT32,
  AK_UINT64,
  AK_FLOAT,
  AK_DOUBLE,
  AK_STRING,
  AK_BINARY,
  AK_LARGE_STRING,
  AK_LARGE_BINARY,
  AK_DATE32,
  AK_DATE64,
  // time32 in seconds or milliseconds, time64 in microseconds or nanoseconds
  AK_TIME32,
  AK_TIME64,
  AK_TIMESTAMP,
  AK_DURATION
};

// The unit of a time, timestamp or duration, as Arrow's time units
enum ARROW_UNIT { AU_SECOND, AU_MILLI, AU_MICRO, AU_NANO };

// How the first chunk of an execution types a column of integers,
// see SqliteArrowColumn::settle_integers().
// AI_INT64 always takes int64, as the internal Arrow fetches do.
// The others are those of DBI's Arrow methods, see dbSendQueryArrow(),
// and type it as dbFetch() does for the `bigint` of the connection:
// int32 if every integer fits, otherwise int64 for "integer64",
// int32 with NULL beyond its range for "integer", double for "numeric",
// and utf8 for "character".
enum ARROW_INTEGERS {
  AI_INT64,
  AI_INTEGER64,
  AI_INTEGER,
  AI_NUMERIC,
  AI_CHARACTER
};

// A kind with the unit and the time zone of its type.
// Types without a unit keep AU_MICRO, those without a time zone an empty one,
// so that equal types compare equal.
struct ArrowColumnType {
  ARROW_KIND kind;
  ARROW_UNIT unit;
  // Empty for a timestamp without a time zone, which holds wall-clock times
  std::string timezone;

  ArrowColumnType(
    const ARROW_KIND kind_ = AK_UNDECIDED,
    const ARROW_UNIT unit_ = AU_MICRO,
    const std::string& timezone_ = std::string()
  )
      : kind(kind_), unit(unit_), timezone(timezone_) {}

  bool operator==(const ArrowColumnType& other) const {
    return kind == other.kind && unit == other.unit &&
           timezone == other.timezone;
  }
  bool operator!=(const ArrowColumnType& other) const {
    return !(*this == other);
  }
};

// A request of column types that the result can't take:
// a type that a column can't build, another number of columns,
// or other types than those that the execution has fixed,
// see SqliteResultImpl::check_arrow_request().
// The DBI Arrow methods raise it as an error of class RSQLite_error_schema.
class ArrowRequestError : public std::runtime_error {
public:
  explicit ArrowRequestError(const std::string& message)
      : std::runtime_error(message) {}
};

#endif  // RSQLITE_SQLITEARROWKIND_H
