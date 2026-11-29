#ifndef RSQLITE_SQLITEPARAMSOURCE_H
#define RSQLITE_SQLITEPARAMSOURCE_H

#include <cpp11.hpp>
#include <boost/noncopyable.hpp>
#include <string>
#include <vector>
#include "sqlite3-cpp.h"
#include "DbArrow.h"
#include <stdexcept>
#include <string>

// A value SQLite refuses to bind, such as one over its length limit,
// with SQLite's result code, such as SQLITE_TOOBIG
class SqliteBindError : public std::runtime_error {
public:
  SqliteBindError(const std::string& message, int code)
      : std::runtime_error(message), code_(code) {}

  int code() const {
    return code_;
  }

private:
  int code_;
};

// The parameter sets bound to a prepared statement, one at a time:
// the statement runs once for each set.
// A source must not leave by the longjmp of an R error,
// which skips the C++ frames of the result:
// the result would stay ready on a statement
// that was reset and only partly bound,
// and the next fetch would step it with the bindings cleared.
// R API calls that can fail go through cpp11's safe wrappers,
// whose exception the result handles like any other error,
// or are made before binding starts.
// SqliteListParamSource reads its vectors with R's API directly,
// as the result did before: that fails only for an ALTREP vector
// whose data pointer can't be taken.
class SqliteParamSource : public boost::noncopyable {
public:
  virtual ~SqliteParamSource();

public:
  // Resets the statement and binds the next set to it, and returns true,
  // or returns false once all sets are bound.
  // A value SQLite refuses to bind throws a SqliteBindError,
  // and a value of a type that can't be bound a std::runtime_error,
  // which the result raises as an error of the statement.
  virtual bool bind_next_row(sqlite3_stmt* stmt) = 0;

protected:
  // Checks SQLite's result code for binding a value,
  // the one at the 1-based position pos of the 0-based parameter set row:
  // the error names the parameter and the row.
  static void check_bind(sqlite3_stmt* stmt, int pos, int64_t row, int rc);
};

// Parameters given as a list of R vectors of equal length,
// one vector per placeholder and one element per set.
// The list protects the vectors for as long as the source lives,
// across the fetches that bind the later sets.
class SqliteListParamSource : public SqliteParamSource {
  cpp11::list params;
  R_xlen_t i, n;

public:
  SqliteListParamSource(const cpp11::list& params_);

public:
  virtual bool bind_next_row(sqlite3_stmt* stmt);

private:
  void bind_parameter(sqlite3_stmt* stmt, int pos, SEXP value_) const;
};

// Parameters given as an Arrow array stream of struct arrays,
// one set per row:
// placeholder k + 1 takes the values of the child `indexes[k]`.
// The constructor checks the schema and only then takes the stream over,
// so that a stream of a type that can't be bound stays with its owner;
// the source releases it when it is destroyed.
// That release() runs unprotected, also from a bind in progress,
// dbClearResult() or a finalizer,
// so it must not raise an R error, as the Arrow C stream interface
// expects of a release callback anyway.
// The arrays are read as the sets are bound.
// The stream's callbacks may call R:
// an R error that leaves them by a longjmp becomes a C++ exception.
// A dictionary binds the values its indices point to.
class SqliteArrowParamSource : public SqliteParamSource {
  nanoarrow::UniqueArrayStream stream;
  nanoarrow::UniqueSchema schema;
  // The types of the children that `indexes` names, in the same order,
  // or of their values for a dictionary
  std::vector<struct ArrowSchemaView> types;
  std::vector<int> indexes;
  nanoarrow::UniqueArray array;
  nanoarrow::UniqueArrayView view;
  // The row of the current array to bind next
  int64_t i;
  // The parameter sets bound so far, over all arrays,
  // for the row that an error names
  int64_t sets;

public:
  SqliteArrowParamSource(
    struct ArrowArrayStream* stream_,
    const std::vector<int>& indexes_
  );

public:
  virtual bool bind_next_row(sqlite3_stmt* stmt);
  const struct ArrowArrayStream* get_stream() const;

private:
  bool next_array();
  void bind_parameter(sqlite3_stmt* stmt, int pos, int64_t row) const;
  struct ArrowBufferView value_bytes(
    sqlite3_stmt* stmt,
    int pos,
    const struct ArrowArrayView* values,
    int64_t row
  ) const;
  std::string where(int pos) const;
};

#endif  // RSQLITE_SQLITEPARAMSOURCE_H
