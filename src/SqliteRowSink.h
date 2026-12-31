#ifndef RSQLITE_SQLITEROWSINK_H
#define RSQLITE_SQLITEROWSINK_H

#include <cpp11/sexp.hpp>
#include <cstdint>
#include <string>
#include <vector>
#include "DbColumnDataType.h"

// Receives the rows that SqliteResultImpl::fetch_into() reads from SQLite.
// The fetch loop owns the statement and does every step;
// a sink only reads the columns of its current row,
// through the statement it was made for, and never steps or resets it.
//
// Per fetch_into(), the calls come in this order:
// begin() once, then takes_row() and append() for each row,
// with remaining() asked before and after each append(),
// then finish() once when the rows end, the sink has enough or declines a row,
// or an SQLite error ends the fetch.
// fetch_into() checks for user interrupts,
// see SqliteResultImpl::check_interrupt(),
// so a sink does not check for them itself.
//
// A sink may throw a C++ exception or raise an R error through cpp11:
// all calls run inside the fetch's protected region,
// so any of them ends the execution, which fetch_into() completes and resets,
// and the caller of fetch_into() discards the sink.
// Such an error, or an interrupt, skips the calls that are left, finish() too:
// a sink frees what it holds in its destructor, which runs in any case.
// A sink raises no warnings: a handler of one couldn't use the result,
// which is busy, see run_guarded() in DbResult.cpp,
// and one made an error would end the execution.
// It collects them for its caller to raise once the fetch has returned.
class SqliteRowSink {
public:
  virtual ~SqliteRowSink() {}

  // Called first, with the column names and the column types
  // as the result knows them: DT_UNKNOWN until the first fetch fixes them.
  // The arguments refer to the result's state,
  // so the sink copies what it needs and keeps no reference.
  virtual void begin(
    const std::vector<std::string>& names,
    const std::vector<DATA_TYPE>& types
  ) {}

  // Called before each append(), with the statement on the row.
  // False ends the fetch without an error and without the row:
  // the statement stays on it, and the next fetch starts with it.
  virtual bool takes_row() {
    return true;
  }

  // Reads the current row of the statement.
  virtual void append() = 0;

  // Rows the sink still accepts, -1 for unbounded.
  // When it returns 0 after an append(), the fetch steps past that row
  // only to read ahead, see SqliteResultImpl::read_ahead(), and ends:
  // an SQLite error of a read-only statement is kept for the next fetch.
  // Otherwise the step must reach the next row for takes_row() to see it,
  // so its error ends this fetch, also if the sink would decline that row.
  // A sink that knows it is full before the next row returns 0 here.
  virtual int64_t remaining() const = 0;

  // Called last, after the last row the sink takes,
  // also when an SQLite error ends the fetch:
  // `failed` is true then, and fetch_into() throws the error after finish().
  // The sink then leaves out the warnings about the columns,
  // since a warning made an error would replace the SQLite error.
  // Returns the rows read before the error, which the error carries to R
  // (see SqliteError), or R's NULL; fetch_into() ignores it unless `failed`.
  // Not called when a call to the sink or an interrupt ends the fetch.
  virtual cpp11::sexp finish(bool failed) = 0;
};

#endif  // RSQLITE_SQLITEROWSINK_H
