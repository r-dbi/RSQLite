#ifndef RSQLITE_SQLITEERROR_H
#define RSQLITE_SQLITEERROR_H

#include <cpp11/sexp.hpp>
#include <memory>
#include <stdexcept>
#include <string>
#include "sqlite3-cpp.h"

// Holds the mutex of a connection, if any, while it lives:
// a call of SQLite and the reading of its error under one,
// so that a call on another thread doesn't replace the error,
// as while an Arrow stream is read there, see SqliteArrowStream.cpp.
// SQLite's mutex is recursive: the call takes it again.
class ConnectionMutex {
  sqlite3_mutex* mutex_;

public:
  explicit ConnectionMutex(sqlite3* conn) : mutex_(sqlite3_db_mutex(conn)) {
    sqlite3_mutex_enter(mutex_);
  }
  ~ConnectionMutex() {
    sqlite3_mutex_leave(mutex_);
  }
  ConnectionMutex(const ConnectionMutex&) = delete;
  ConnectionMutex& operator=(const ConnectionMutex&) = delete;
};

// An error from SQLite, or from a parameter that cannot be bound,
// with SQLite's result code and extended result code:
// SQLITE_ERROR for a parameter of a type that cannot be bound.
// The error of a fetch also carries the rows that the fetch read before it,
// and result_fetch() returns it to R instead, see there.
// It leaves the C++ code through with_sqlite_errors() at the entry points,
// which raises it as an RSQLite_error condition, see R/conditions.R.
class SqliteError : public std::runtime_error {
public:
  SqliteError(const std::string& message, int extended_code)
      : std::runtime_error(message), extended_code_(extended_code) {}

  // Takes over `rows` without calling R's API,
  // so that the error can be made outside of cpp11::unwind_protect()
  SqliteError(const std::string& message, int extended_code, cpp11::sexp&& rows)
      : std::runtime_error(message),
        extended_code_(extended_code),
        rows_(std::move(rows)) {}

  // The error SQLite reports for `rc` on the connection:
  // sqlite3_extended_errcode() gives the extended code if it belongs to `rc`
  static SqliteError from_connection(
    const std::string& message,
    sqlite3* conn,
    int rc
  ) {
    int extended_code = sqlite3_extended_errcode(conn);
    if ((extended_code & 0xff) != (rc & 0xff)) {
      extended_code = rc;
    }
    return SqliteError(message, extended_code);
  }

  int extended_code() const {
    return extended_code_;
  }

  // The rows of a fetch, or NULL.
  // The move leaves this error without them and calls no R API,
  // so that it can run in a catch block.
  std::unique_ptr<cpp11::sexp> take_rows() {
    return std::unique_ptr<cpp11::sexp>(new cpp11::sexp(std::move(rows_)));
  }

private:
  int extended_code_;
  cpp11::sexp rows_;
};

// Calls signal_sqlite_error() in R, which raises an RSQLite_error condition.
// The R error unwinds the C++ frames through cpp11,
// like any R error from R code that cpp11 calls.
// Defined in result.cpp.
[[noreturn]] void signal_sqlite_error(
  const std::string& message,
  int extended_code
);

// Runs the body of an entry point
// and raises a SqliteError that leaves it as an RSQLite_error condition.
// The condition is signaled after the body's C++ frames have unwound,
// and outside of the catch block:
// its handlers run R code, which may use the result again.
template <typename F>
auto with_sqlite_errors(F&& body) -> decltype(body()) {
  std::string message;
  int extended_code = SQLITE_ERROR;
  try {
    return body();
  } catch (const SqliteError& e) {
    message = e.what();
    extended_code = e.extended_code();
  }
  signal_sqlite_error(message, extended_code);
}

#endif  // RSQLITE_SQLITEERROR_H
