#include "pch.h"
#include "RSQLite_types.h"
#include "SqliteError.h"
#include <stdexcept>

// #include "DbResult.h"

// An integer while it fits, a double beyond INT_MAX, where R integers end
static SEXP row_count_as_sexp(int64_t n) {
  if (n <= INT_MAX) {
    return cpp11::as_sexp(static_cast<int>(n));
  }
  return cpp11::as_sexp(static_cast<double>(n));
}

// Looked up on every call rather than cached in a static,
// so that a reloaded namespace is honored; this only runs on errors.
// `rows` is NULL for an error that is not one of a fetch.
void signal_sqlite_error(
  const std::string& message,
  int extended_code,
  SEXP rows
) {
  cpp11::function signal = cpp11::package("RSQLite")["signal_sqlite_error"];
  signal(message, extended_code, rows);

  // signal_sqlite_error() always raises an error; an unreachable fallback.
  throw std::runtime_error(message);  // # nocov
}

[[cpp11::register]]
cpp11::external_pointer<DbResult> result_create(
  DbConnectionPtr* con,
  std::string sql
) {
  return with_sqlite_errors([&] {
    (*con)->check_connection();
    DbResult* res = SqliteResult::create_and_send_query(*con, sql);
    cpp11::external_pointer<DbResult> res_(res, true);
    R_SetExternalPtrTag(res_, result_tag());
    return res_;
  });
}

[[cpp11::register]]
void result_release(cpp11::external_pointer<DbResult> res) {
  DbResult* ptr = res.get();
  // Already cleared, also without the tag, as with new("SQLiteResult")
  // or a result saved by an RSQLite that didn't tag its results
  if (ptr == NULL) {
    return;
  }
  check_result_tag(res);
  if (ptr->busy()) {
    // Freeing it would pull the statement from under the running fetch.
    // A C++ exception, not cpp11::stop(), so that the cpp11 entry point
    // unwinds the C++ frames also with cpp11 < 0.4.6.
    throw std::runtime_error(
      "Can't clear a result, or send a query on its connection, "
      "while one of its fetches or binds is running, "
      "as from a warning or busy handler."
    );
  }
  res.reset();
}

[[cpp11::register]]
bool result_valid(cpp11::external_pointer<DbResult> res_) {
  DbResult* res = res_.get();
  // Expired, also without the tag, as in result_release()
  if (res == NULL) {
    return false;
  }
  check_result_tag(res_);
  return res->is_active();
}

[[cpp11::register]]
cpp11::list result_fetch(DbResult* res, const int n) {
  return with_sqlite_errors([&] { return res->fetch(n); });
}

[[cpp11::register]]
void result_bind(DbResult* res, cpp11::list params) {
  with_sqlite_errors([&] { res->bind(params); });
}

[[cpp11::register]]
bool result_has_completed(DbResult* res) {
  return res->complete();
}

[[cpp11::register]]
SEXP result_rows_fetched(DbResult* res) {
  return row_count_as_sexp(res->n_rows_fetched());
}

[[cpp11::register]]
SEXP result_rows_affected(DbResult* res) {
  return row_count_as_sexp(res->n_rows_affected());
}

[[cpp11::register]]
cpp11::list result_column_info(DbResult* res) {
  return res->get_column_info();
}

[[cpp11::register]]
cpp11::strings result_get_placeholder_names(SqliteResult* res) {
  return res->get_placeholder_names();
}

// For the tests: a count of rows from R.
// The cast to int64_t is undefined for a value that it can't hold,
// so the range is checked first; the check also fails for NA and NaN.
static int64_t row_count_from_double(double n) {
  if (!(n >= 0 && n <= 9007199254740992.0) ||
      static_cast<double>(static_cast<int64_t>(n)) != n) {
    cpp11::stop("`n` must be a whole number from 0 to 2^53.");
  }
  return static_cast<int64_t>(n);
}

// For the tests: sets the number of rows fetched from the statement
[[cpp11::register]]
void result_set_rows_fetched(SqliteResult* res, double n) {
  res->set_rows_fetched(row_count_from_double(n));
}

// For the tests: sets the number of rows the statement has changed so far
[[cpp11::register]]
void result_set_rows_affected(SqliteResult* res, double n) {
  res->set_rows_affected(row_count_from_double(n));
}
