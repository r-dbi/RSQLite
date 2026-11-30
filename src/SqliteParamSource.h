#ifndef RSQLITE_SQLITEPARAMSOURCE_H
#define RSQLITE_SQLITEPARAMSOURCE_H

#include <cpp11.hpp>
#include <boost/noncopyable.hpp>
#include "sqlite3-cpp.h"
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
  static void check_bind(sqlite3_stmt* stmt, int pos, R_xlen_t row, int rc);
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

#endif  // RSQLITE_SQLITEPARAMSOURCE_H
