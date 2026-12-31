#ifndef RSQLITE_SQLITEPARAMSOURCE_H
#define RSQLITE_SQLITEPARAMSOURCE_H

#include <cpp11.hpp>
#include <boost/noncopyable.hpp>
#include "sqlite3-cpp.h"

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
  void bind_parameter(
    sqlite3_stmt* stmt,
    int pos,
    R_xlen_t row,
    SEXP value_
  ) const;
};

#endif  // RSQLITE_SQLITEPARAMSOURCE_H
