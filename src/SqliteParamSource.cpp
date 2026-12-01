#include "pch.h"
#include "SqliteParamSource.h"
#include "SqliteError.h"
#include "integer64.h"

SqliteParamSource::~SqliteParamSource() {}

// A value SQLite refuses to bind, such as one over its length limit,
// would otherwise be bound as NULL.
// The SqliteError carries SQLite's result code,
// so that read_ahead() can keep it like the error of a step.
void SqliteParamSource::check_bind(
  sqlite3_stmt* stmt,
  int pos,
  R_xlen_t row,
  int rc
) {
  if (rc == SQLITE_OK) {
    return;
  }

  sqlite3* conn = sqlite3_db_handle(stmt);
  std::string message = "Can't bind parameter " + std::to_string(pos);
  const char* name = sqlite3_bind_parameter_name(stmt, pos);
  if (name != NULL) {
    message += std::string(" (") + name + ")";
  }
  message +=
    " in row " + std::to_string(row + 1) + ": " + sqlite3_errmsg(conn) + ".";
  throw SqliteError::from_connection(message, conn, rc);
}

// SqliteListParamSource ///////////////////////////////////////////////////////

SqliteListParamSource::SqliteListParamSource(const cpp11::list& params_)
    : params(params_), i(0), n(0) {
  if (params.size() > 0) {
    n = Rf_xlength(params[0]);
  }
}

bool SqliteListParamSource::bind_next_row(sqlite3_stmt* stmt) {
  if (i >= n) {
    return false;
  }

  // Advances before binding, as the result did,
  // so that a set that fails to bind isn't bound again by the next call
  const R_xlen_t row = i++;

  sqlite3_reset(stmt);
  sqlite3_clear_bindings(stmt);

  for (R_xlen_t j = 0; j < params.size(); ++j) {
    // sqlite parameters are 1-indexed
    bind_parameter(stmt, (int)j + 1, row, params[j]);
  }

  return true;
}

void SqliteListParamSource::bind_parameter(
  sqlite3_stmt* stmt,
  int pos,
  R_xlen_t row,
  SEXP value_
) const {
  int rc = SQLITE_OK;
  if (TYPEOF(value_) == LGLSXP) {
    int value = LOGICAL(value_)[row];
    if (value == NA_LOGICAL) {
      rc = sqlite3_bind_null(stmt, pos);
    } else {
      rc = sqlite3_bind_int(stmt, pos, value);
    }
  } else if (TYPEOF(value_) == INT64SXP && Rf_inherits(value_, "integer64")) {
    int64_t value = INTEGER64(value_)[row];
    if (value == NA_INTEGER64) {
      rc = sqlite3_bind_null(stmt, pos);
    } else {
      rc = sqlite3_bind_int64(stmt, pos, value);
    }
  } else if (TYPEOF(value_) == INTSXP) {
    int value = INTEGER(value_)[row];
    if (value == NA_INTEGER) {
      rc = sqlite3_bind_null(stmt, pos);
    } else {
      rc = sqlite3_bind_int(stmt, pos, value);
    }
  } else if (TYPEOF(value_) == REALSXP) {
    double value = REAL(value_)[row];
    if (value == NA_REAL) {
      rc = sqlite3_bind_null(stmt, pos);
    } else {
      rc = sqlite3_bind_double(stmt, pos, value);
    }
  } else if (TYPEOF(value_) == STRSXP) {
    SEXP value = STRING_ELT(value_, row);
    if (value == NA_STRING) {
      rc = sqlite3_bind_null(stmt, pos);
    } else {
      rc = sqlite3_bind_text(stmt, pos, CHAR(value), -1, SQLITE_TRANSIENT);
    }
  } else if (TYPEOF(value_) == VECSXP) {
    SEXP value = VECTOR_ELT(value_, row);
    if (TYPEOF(value) == NILSXP) {
      rc = sqlite3_bind_null(stmt, pos);
    } else if (TYPEOF(value) == RAWSXP) {
      rc = sqlite3_bind_blob(
        stmt,
        pos,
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

  check_bind(stmt, pos, row, rc);
}
