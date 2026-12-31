#ifndef RSQLITE_SQLITEPARAMSOURCE_H
#define RSQLITE_SQLITEPARAMSOURCE_H

#include <cpp11.hpp>
#include <boost/noncopyable.hpp>
#include <cstdint>
#include <string>
#include <vector>
#include "sqlite3-cpp.h"
#include "DbArrow.h"

// The parameter sets bound to a prepared statement, one at a time:
// the statement runs once for each set.
// A source must not leave by the longjmp of an R error,
// which skips the C++ frames of the result.
// In a fetch, cpp11::unwind_protect() turns such an error into an exception,
// see SqliteResultImpl::fetch_rows(),
// but in dbBind(), past a first set that returns no row,
// the result would stay ready on a statement
// that was reset and only partly bound.
// R API calls that can fail go through cpp11's safe wrappers,
// or are made before binding starts.
// SqliteListParamSource reads its vectors with R's API directly,
// as the result did before: that fails only for an ALTREP vector
// whose data pointer can't be taken, see #874.
class SqliteParamSource : public boost::noncopyable {
public:
  virtual ~SqliteParamSource();

public:
  // Resets the statement and binds the next set to it, and returns true,
  // or returns false once all sets are bound.
  // Each call moves on to the next set, also if binding fails:
  // a set that was refused isn't bound again.
  // A value that can't be bound throws a SqliteError:
  // with SQLite's result code for a value SQLite refuses,
  // such as one over its length limit,
  // and with SQLITE_ERROR for a value of a type that can't be bound.
  virtual bool bind_next_row(sqlite3_stmt* stmt) = 0;

  // Whether bind_next_row() would read R objects or call R,
  // which only R's main thread may do:
  // a read of an Arrow stream on another thread leaves the set
  // to R's main thread then, see SqliteResultImpl::step_done()
  virtual bool next_row_calls_r() const = 0;

  // Reads the rest of the sets that need R, so that a read of an Arrow stream
  // of the result on another thread can bind them, see SqliteArrowStream.cpp
  virtual void read_to_end() {}

protected:
  // Checks SQLite's result code for binding a value,
  // the one at the 1-based position pos of the 0-based parameter set row:
  // the error names the parameter and the row.
  static void check_bind(sqlite3_stmt* stmt, int pos, R_xlen_t row, int rc);
  // "Can't bind parameter <pos> (<name>) in row <row + 1>",
  // the start of the message of a value that can't be bound
  static std::string bind_error_prefix(
    sqlite3_stmt* stmt,
    int pos,
    R_xlen_t row
  );
};

// Parameters given as a list of R vectors of equal length,
// one vector per placeholder and one element per set.
// The constructor checks the type of every vector and list element,
// so that a list with a vector that can't be bound throws before binding,
// and the result keeps its previous bind, as for an Arrow stream.
// The list protects the vectors for as long as the source lives,
// across the fetches that bind the later sets.
class SqliteListParamSource : public SqliteParamSource {
  cpp11::list params;
  R_xlen_t i, n;

public:
  SqliteListParamSource(const cpp11::list& params_);

public:
  virtual bool bind_next_row(sqlite3_stmt* stmt);
  // While a set is left, whose values are R vectors
  virtual bool next_row_calls_r() const;

private:
  static void check_type(SEXP value_);
  void bind_parameter(
    sqlite3_stmt* stmt,
    int pos,
    R_xlen_t row,
    SEXP value_
  ) const;
};

// How the values of an Arrow parameter bind:
// `type` is the type of the values, the type of the dictionary's values
// for a dictionary array, and `scale` the factor that converts a temporal
// value to the number that nanoarrow converts it to in R,
// such as seconds for a timestamp in milliseconds, see bind_parameter()
struct SqliteArrowParamType {
  enum ArrowType type;
  double scale;
};

// Parameters given as an Arrow array stream of struct arrays,
// one set per row: placeholder k + 1 takes the values of child `indexes[k]`.
// The constructor checks the schema and only then takes the stream over,
// so that a stream of a type that can't be bound stays with its owner,
// and the result keeps its previous bind.
// The arrays are read as the sets are bound, see next_array().
// The stream's callbacks may call R:
// an R error that leaves them by a longjmp becomes a C++ exception.
// The source releases the stream when it is destroyed, unprotected,
// also from dbClearResult() or a finalizer:
// as the Arrow C stream interface expects, its release() raises no R error.
class SqliteArrowParamSource : public SqliteParamSource {
  nanoarrow::UniqueArrayStream stream;
  nanoarrow::UniqueSchema schema;
  std::vector<int> indexes;
  // The types of the children that `indexes` names, in the same order
  std::vector<SqliteArrowParamType> types;
  nanoarrow::UniqueArray array;
  nanoarrow::UniqueArrayView view;
  // The row of the current array to bind next
  int64_t i;
  // The sets bound so far, over all arrays, for the row that an error names
  int64_t sets;
  // Set once the stream has ended, see next_array()
  bool ended;
  // The arrays that read_to_end() read, which next_array() takes first
  std::vector<nanoarrow::UniqueArray> read_arrays;
  size_t next_read_array;
  // Set by read_to_end() once the stream is read to its end or has failed,
  // with the error of its failure, if any
  bool read_all;
  std::string read_error;

public:
  SqliteArrowParamSource(
    sqlite3_stmt* stmt,
    struct ArrowArrayStream* stream_,
    const std::vector<int>& indexes_
  );

  // The types of the children that `indexes` names in the struct `schema`,
  // or a SqliteError that names the first placeholder of `stmt`
  // whose type can't be bound
  static std::vector<SqliteArrowParamType> check_types(
    sqlite3_stmt* stmt,
    const struct ArrowSchema* schema,
    const std::vector<int>& indexes
  );

  // Whether a column of the type `child` can be bound, as check_types() checks
  static bool can_bind_column(const struct ArrowSchema* child);

public:
  virtual bool bind_next_row(sqlite3_stmt* stmt);
  // When the next set needs the next array of the stream,
  // also to tell that the stream has ended, unless read_to_end() read it:
  // a stream may be implemented in R, so it is read on R's main thread only
  virtual bool next_row_calls_r() const;
  // Reads the arrays of the stream that are left, holding them in memory.
  // A failure of the stream comes when its array would have been read.
  virtual void read_to_end();

private:
  bool next_array(sqlite3_stmt* stmt);
  void check_dictionary_indexes(sqlite3_stmt* stmt) const;
  void check_offsets(sqlite3_stmt* stmt) const;
  void bind_parameter(
    sqlite3_stmt* stmt,
    int pos,
    int64_t row,
    int64_t set
  ) const;
};

#endif  // RSQLITE_SQLITEPARAMSOURCE_H
