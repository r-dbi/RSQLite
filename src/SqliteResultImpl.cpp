#include <cpp11.hpp>
#include "pch.h"
#include "SqliteResultImpl.h"
#include "SqliteDataFrame.h"
#include "DbColumnStorage.h"
#include "DbConnection.h"
#include "integer64.h"
#include "SqliteError.h"
#include <exception>
#include <stdexcept>

// Construction ////////////////////////////////////////////////////////////////

SqliteResultImpl::SqliteResultImpl(
  const DbConnectionPtr& conn_,
  const std::string& sql,
  bool is_statement
)
    : conn(conn_->conn()),
      stmt(prepare(conn, sql)),
      cache(stmt),
      complete_(false),
      ready_(false),
      bind_started_(false),
      run_to_end_(
        is_statement && !sqlite3_stmt_readonly(stmt) &&
        sqlite3_stmt_isexplain(stmt) == 0
      ),
      rows_dropped_(false),
      nrows_(0),
      total_changes_start_(sqlite3_total_changes64(conn)),
      group_(0),
      groups_(0),
      types_(get_initial_field_types(cache.ncols_)),
      with_alt_types_(conn_->with_alt_types()),
      check_utf8_(conn_->check_utf8()),
      error_kept_(false),
      kept_error_code_(SQLITE_OK) {
  try {
    if (cache.nparams_ == 0) {
      after_bind(true);
    }
  } catch (...) {
    sqlite3_finalize(stmt);
    stmt = NULL;
    throw;
  }
}

SqliteResultImpl::~SqliteResultImpl() {
  try {
    sqlite3_finalize(stmt);
  } catch (...) {}
}

// Cache ///////////////////////////////////////////////////////////////////////

SqliteResultImpl::_cache::_cache(sqlite3_stmt* stmt)
    : names_(get_column_names(stmt)),
      ncols_(names_.size()),
      nparams_(sqlite3_bind_parameter_count(stmt)) {}

std::vector<std::string> SqliteResultImpl::_cache::get_column_names(
  sqlite3_stmt* stmt
) {
  int ncols = sqlite3_column_count(stmt);

  std::vector<std::string> names;
  for (int j = 0; j < ncols; ++j) {
    names.push_back(sqlite3_column_name(stmt, j));
  }

  return names;
}

// We guess the correct R type for each column from the declared column type,
// if possible.  The type of the column can be amended as new values come in,
// but will be fixed after the first call to fetch().
std::vector<DATA_TYPE> SqliteResultImpl::get_initial_field_types(
  const size_t ncols
) {
  std::vector<DATA_TYPE> types(ncols);
  std::fill(types.begin(), types.end(), DT_UNKNOWN);
  return types;
}

sqlite3_stmt* SqliteResultImpl::prepare(sqlite3* conn, const std::string& sql) {
  sqlite3_stmt* stmt = NULL;

  const char* tail = NULL;

  int rc = sqlite3_prepare_v2(
    conn,
    sql.c_str(),
    (int)std::min(sql.size() + 1, (size_t)INT_MAX),
    &stmt,
    &tail
  );
  if (rc != SQLITE_OK) {
    raise_sqlite_exception(conn, rc);
  }
  if (tail) {
    while (isspace(*tail)) {
      ++tail;
    }
    if (*tail) {
      cpp11::warning("Ignoring remaining part of query: %s", tail);
    }
  }

  return stmt;
}

void SqliteResultImpl::init(bool params_have_rows) {
  ready_ = true;
  nrows_ = 0;
  complete_ = !params_have_rows;
}

// Publics /////////////////////////////////////////////////////////////////////

void SqliteResultImpl::close() {}

bool SqliteResultImpl::complete() const {
  return complete_;
}

int64_t SqliteResultImpl::n_rows_fetched() {
  return nrows_;
}

// Before the first bind, NA_INTEGER,
// which result_rows_affected() returns as NA.
// Changes count from the latest bind, also if it failed.
int64_t SqliteResultImpl::n_rows_affected() {
  if (!ready_ && !bind_started_) {
    return NA_INTEGER;
  }
  return sqlite3_total_changes64(conn) - total_changes_start_;
}

void SqliteResultImpl::set_rows_fetched(int64_t n) {
  nrows_ = n;
}

void SqliteResultImpl::set_rows_affected(int64_t n) {
  total_changes_start_ = sqlite3_total_changes64(conn) - n;
}

void SqliteResultImpl::bind(const cpp11::list& params) {
  if (cache.nparams_ == 0) {
    cpp11::stop("Query does not require parameters.");
  }

  if (params.size() != cache.nparams_) {
    cpp11::stop(
      "Query requires %i params; %i supplied.",
      cache.nparams_,
      static_cast<int>(params.size())
    );
  }

  set_params(params);

  SEXP first_col = cpp11::as_sexp(params[0]);
  groups_ = Rf_length(first_col);
  group_ = 0;

  total_changes_start_ = sqlite3_total_changes64(conn);
  bind_started_ = true;

  // Until the first row is bound, the result counts as unbound,
  // so that a failed bind doesn't leave the previous binding's state behind.
  ready_ = false;
  complete_ = false;
  nrows_ = 0;

  // A new execution starts: the error kept from the previous one is dropped
  error_kept_ = false;
  rows_dropped_ = false;
  kept_error_.clear();
  kept_error_code_ = SQLITE_OK;

  try {
    bool has_params = bind_row();
    after_bind(has_params);
  } catch (...) {
    // Parameters that fail to bind or to execute leave the result unbound,
    // whichever row fails:
    // fetching asks for a new bind instead of running them again,
    // dbHasCompleted() returns FALSE,
    // and dbGetRowsAffected() counts the changes since this bind
    params_ = cpp11::list();
    groups_ = 0;
    ready_ = false;
    complete_ = false;
    nrows_ = 0;
    throw;
  }
}

cpp11::list SqliteResultImpl::fetch(const int n_max) {
  if (!ready_) {
    cpp11::stop("Query needs to be bound before fetching");
  }

  int n = 0;
  cpp11::list out;

  if (n_max != 0) {
    out = fetch_rows(n_max, n);
  } else {
    out = peek_first_row();
  }

  return out;
}

cpp11::list SqliteResultImpl::get_column_info() {
  using namespace cpp11::literals;
  peek_first_row();

  cpp11::writable::strings names(cache.names_.size());
  auto it = cache.names_.begin();
  for (int i = 0; i < names.size(); i++, it++) {
    names[i] = *it;
  }

  cpp11::writable::strings types(cache.ncols_);
  for (size_t i = 0; i < cache.ncols_; i++) {
    switch (types_[i]) {
    case DT_DATE:
      types[i] = "Date";
      break;
    case DT_DATETIME:
      types[i] = "POSIXct";
      break;
    case DT_TIME:
      types[i] = "hms";
      break;
    default:
      types[i] =
        Rf_type2char(DbColumnStorage::sexptype_from_datatype(types_[i]));
      break;
    }
  }

  return cpp11::list({ "name"_nm = names, "type"_nm = types });
}

// Publics (custom) ////////////////////////////////////////////////////////////

cpp11::strings SqliteResultImpl::get_placeholder_names() const {
  int n = sqlite3_bind_parameter_count(stmt);

  cpp11::writable::strings res(n);

  for (int i = 0; i < n; ++i) {
    const char* placeholder_name = sqlite3_bind_parameter_name(stmt, i + 1);
    if (placeholder_name == NULL) {
      placeholder_name = "";
    } else {
      ++placeholder_name;
    }
    res[i] = placeholder_name;
  }

  return res;
}

// Privates ////////////////////////////////////////////////////////////////////

void SqliteResultImpl::set_params(const cpp11::list& params) {
  params_ = params;
}

bool SqliteResultImpl::bind_row() {
  if (group_ >= groups_) {
    return false;
  }

  sqlite3_reset(stmt);
  sqlite3_clear_bindings(stmt);

  for (R_xlen_t j = 0; j < params_.size(); ++j) {
    // sqlite parameters are 1-indexed
    bind_parameter_pos((int)j + 1, params_[j]);
  }

  return true;
}

void SqliteResultImpl::bind_parameter_pos(int j, SEXP value_) {
  int rc = SQLITE_OK;
  if (TYPEOF(value_) == LGLSXP) {
    int value = LOGICAL(value_)[group_];
    if (value == NA_LOGICAL) {
      rc = sqlite3_bind_null(stmt, j);
    } else {
      rc = sqlite3_bind_int(stmt, j, value);
    }
  } else if (TYPEOF(value_) == INT64SXP && Rf_inherits(value_, "integer64")) {
    int64_t value = INTEGER64(value_)[group_];
    if (value == NA_INTEGER64) {
      rc = sqlite3_bind_null(stmt, j);
    } else {
      rc = sqlite3_bind_int64(stmt, j, value);
    }
  } else if (TYPEOF(value_) == INTSXP) {
    int value = INTEGER(value_)[group_];
    if (value == NA_INTEGER) {
      rc = sqlite3_bind_null(stmt, j);
    } else {
      rc = sqlite3_bind_int(stmt, j, value);
    }
  } else if (TYPEOF(value_) == REALSXP) {
    double value = REAL(value_)[group_];
    if (value == NA_REAL) {
      rc = sqlite3_bind_null(stmt, j);
    } else {
      rc = sqlite3_bind_double(stmt, j, value);
    }
  } else if (TYPEOF(value_) == STRSXP) {
    SEXP value = STRING_ELT(value_, group_);
    if (value == NA_STRING) {
      rc = sqlite3_bind_null(stmt, j);
    } else {
      rc = sqlite3_bind_text(stmt, j, CHAR(value), -1, SQLITE_TRANSIENT);
    }
  } else if (TYPEOF(value_) == VECSXP) {
    SEXP value = VECTOR_ELT(value_, group_);
    if (TYPEOF(value) == NILSXP) {
      rc = sqlite3_bind_null(stmt, j);
    } else if (TYPEOF(value) == RAWSXP) {
      rc = sqlite3_bind_blob(
        stmt,
        j,
        RAW(value),
        Rf_length(value),
        SQLITE_TRANSIENT
      );
    } else {
      throw SqliteError(
        "Can only bind lists of raw vectors (or NULL)",
        SQLITE_ERROR
      );
    }
  } else {
    throw SqliteError(
      std::string("Don't know how to handle parameter of type ") +
        Rf_type2char(TYPEOF(value_)) + ".",
      SQLITE_ERROR
    );
  }

  if (rc != SQLITE_OK) {
    raise_bind_exception(j, rc);
  }
}

void SqliteResultImpl::after_bind(bool params_have_rows) {
  init(params_have_rows);
  if (params_have_rows) {
    step();
  }
}

cpp11::list SqliteResultImpl::fetch_rows(const int n_max, int& n) {
  n = (n_max < 0) ? 100 : n_max;

  SqliteDataFrame
    data(stmt, cache.names_, n_max, types_, with_alt_types_, check_utf8_);

  if (complete_ && data.get_ncols() == 0) {
    // Through cpp11, so that an error made of it unwinds the C++ frames
    cpp11::warning(
      "%s",
      "`dbGetQuery()`, `dbSendQuery()` and `dbFetch()` should only be used "
      "with `SELECT` queries. Did you mean `dbExecute()`, `dbSendStatement()` "
      "or `dbGetRowsAffected()`?"
    );
  }
  if (rows_dropped_) {
    // Once per bind
    rows_dropped_ = false;
    cpp11::warning(
      "%s",
      "The rows of a statement sent with `dbSendStatement()` were discarded. "
      "Use `dbSendQuery()` or `dbGetQuery()` to fetch them."
    );
  }

  // Rows count as fetched once they are returned,
  // also in the condition of an SQLite error that ends the fetch:
  // not if their conversion fails
  int64_t n_fetched = 0;
  cpp11::list out;
  // An SQLite error of a step or the kept error,
  // raised after the rows read before it are made a data frame
  bool failed = false;
  std::string error_message;
  int error_code = SQLITE_OK;
  cpp11::sexp error_rows;
  try {
    // An R error that R's API raises while values are read, such as a failed
    // allocation, longjmps instead of unwinding the C++ frames.
    // cpp11::unwind_protect() turns it into a cpp11::unwind_exception,
    // which the catch below sees and cpp11's entry point resumes.
    // A C++ exception must not leave through the C frames of R_UnwindProtect(),
    // so it is kept and thrown again after.
    std::exception_ptr cpp_error;
    cpp11::unwind_protect([&] {
      try {
        if (error_kept_) {
          // The step past the rows of the previous fetch failed:
          // this fetch has no rows
          failed = true;
          error_message = kept_error_;
          error_code = kept_error_code_;
        }
        while (!failed && !complete_) {
          data.set_col_values();
          ++n_fetched;
          bool more = data.advance();
          try {
            // The step past the last row of a full fetch only reads ahead
            if (more) {
              step();
            } else {
              read_ahead();
            }
          } catch (const SqliteError& e) {
            // The row before the failed step is read and kept
            failed = true;
            error_message = e.what();
            error_code = e.extended_code();
          }
          if (!more) {
            break;
          }
        }

        // Without the warnings about the values if the fetch failed:
        // a warning made an error or left by a handler would replace
        // the SQLite error, and its rows with it
        out = data.get_data(types_, !failed);
        if (failed) {
          error_rows = static_cast<SEXP>(out);
        }
      } catch (...) {
        cpp_error = std::current_exception();
      }
    });
    if (cpp_error) {
      std::rethrow_exception(cpp_error);
    }
    if (failed) {
      nrows_ += n_fetched;
      throw SqliteError(error_message, error_code, std::move(error_rows));
    }
  } catch (...) {
    // An error that unwinds through the C++ frames of a fetch ends the
    // execution: a failed step or a kept error, an error that the conversion
    // raises, a warning raised through cpp11 that becomes an error
    // or that a handler leaves the fetch on, or an interrupt.
    // Stepping again would silently restart a statement that failed,
    // and fetching again would convert the same value again
    // or go on after the rows of this fetch.
    // Resetting the statement ends it, so that it releases its read lock.
    // The statement is still there: a handler can't clear the result while
    // the fetch runs, see run_guarded() in DbResult.cpp.
    // Nothing here calls R's API: the error is still unwinding.
    complete_ = true;
    error_kept_ = false;
    kept_error_.clear();
    kept_error_code_ = SQLITE_OK;
    sqlite3_reset(stmt);
    throw;
  }

  nrows_ += n_fetched;
  return out;
}

// A failed step ends the execution for every caller, and its error,
// a SqliteError, reaches R at the entry point:
// stepping again would silently restart a statement that failed.
// Resetting the statement ends it, also for the first step in dbBind().
// A statement that writes and returns rows, such as INSERT ... RETURNING,
// stops on its first row; if it was sent with dbSendStatement(),
// no fetch reads its rows, so the first step runs it to the end instead,
// dropping the rows:
// every parameter set runs, an error of any of them is raised,
// and SQLite counts the changes, which it does when the statement finishes.
// A PRAGMA that writes and returns a row also drops it,
// and dbFetch() warns about the rows dropped.
// A statement that only reads changes nothing, nor does EXPLAIN,
// and its rows are left to dbFetch() as before.
// An interrupt, checked every 1000 steps, ends the execution like an error:
// cpp11 turns it into a C++ exception that unwinds through the catch below.
void SqliteResultImpl::step() {
  try {
    for (unsigned int n = 1;; ++n) {
      // TRUE: the next parameter set is bound
      if (!step_run()) {
        // On a row, or past the last parameter set
        if (complete_ || !run_to_end_) {
          break;
        }
        rows_dropped_ = true;
      }
      if (n % 1000 == 0) {
        cpp11::check_user_interrupt();
      }
    }
  } catch (...) {
    complete_ = true;
    sqlite3_reset(stmt);
    throw;
  }
}

// Steps past the last row of a full fetch.
// This step only tells whether the result is complete,
// and finishes the statement if it is, so that it releases its locks.
// For a read-only statement,
// an error is kept for the next fetch instead of costing the rows of this one;
// SQLite's message and result code are saved now,
// before later calls overwrite them.
// A statement that writes raises the error at once:
// this step may commit the write or run the next parameter set,
// and a kept error that no fetch raises would lose the failure.
// An interrupt, checked every 1000 parameter sets that return no row,
// isn't kept: it ends the fetch, which completes the result.
void SqliteResultImpl::read_ahead() {
  try {
    for (unsigned int n = 1; step_run(); ++n) {
      if (n % 1000 == 0) {
        cpp11::check_user_interrupt();
      }
    }
  } catch (const SqliteError& e) {
    if (!sqlite3_stmt_readonly(stmt)) {
      throw;
    }
    error_kept_ = true;
    kept_error_ = e.what();
    kept_error_code_ = e.extended_code();
    // The next fetch raises the error, which completes the result:
    // until then, dbHasCompleted() stays FALSE,
    // also for a value SQLite refused to bind.
    complete_ = false;
  }
}

bool SqliteResultImpl::step_run() {
  int rc = sqlite3_step(stmt);

  switch (rc) {
  case SQLITE_DONE:
    return step_done();
  case SQLITE_ROW:
    return false;
  default:
    throw SqliteError::from_connection(sqlite3_errmsg(conn), conn, rc);
  }
}

bool SqliteResultImpl::step_done() {
  ++group_;
  bool more_params = bind_row();

  if (!more_params) {
    complete_ = true;
  }

  return more_params;
}

cpp11::list SqliteResultImpl::peek_first_row() {
  SqliteDataFrame
    data(stmt, cache.names_, 1, types_, with_alt_types_, check_utf8_);

  // Before a bind, after a failed bind, and after a failed step,
  // the statement is on no row:
  // the kept error is left for the next fetch that reads rows.
  // An error while converting the row leaves the result as it is,
  // because peeking reads no row.
  if (ready_ && !complete_ && !error_kept_) {
    data.set_col_values();
  }
  // Not calling data.advance(), remains a zero-row data frame

  return data.get_data(types_);
}

// Throws a C++ exception rather than an R error:
// the entry point raises it as an RSQLite_error condition.
void SqliteResultImpl::raise_sqlite_exception(sqlite3* conn, int rc) {
  throw SqliteError::from_connection(sqlite3_errmsg(conn), conn, rc);
}

// A value SQLite refuses to bind, such as one over its length limit,
// would otherwise be bound as NULL.
// The result is marked complete, so that no fetch reads the reset statement;
// in dbBind(), the result is left unbound instead.
// The next dbBind() resets the statement and binds afresh.
// It throws a SqliteError with SQLite's result code,
// so that read_ahead() can keep it like the error of a step.
void SqliteResultImpl::raise_bind_exception(int j, int rc) {
  complete_ = true;
  std::string message = "Can't bind parameter " + std::to_string(j);
  const char* name = sqlite3_bind_parameter_name(stmt, j);
  if (name != NULL) {
    message += std::string(" (") + name + ")";
  }
  message +=
    " in row " + std::to_string(group_ + 1) + ": " + sqlite3_errmsg(conn) + ".";
  throw SqliteError::from_connection(message, conn, rc);
}
