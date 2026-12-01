#include "pch.h"
#include "DbConnection.h"

DbConnection::DbConnection(
  const std::string& path,
  const bool allow_ext,
  const int flags,
  const std::string& vfs,
  bool with_alt_types,
  bool check_utf8
)
    : pConn_(NULL),
      with_alt_types_(with_alt_types),
      check_utf8_(check_utf8),
      busy_callback_(NULL) {
  // Get the underlying database connection
  // Always ensure URI filenames are enabled so that parameters like vfs= and
  // immutable= work.
  int rc = sqlite3_open_v2(
    path.c_str(),
    &pConn_,
    flags | SQLITE_OPEN_URI,
    vfs.empty() ? NULL : vfs.c_str()
  );
  if (rc != SQLITE_OK) {
    // SQLite usually allocates a handle even when opening fails,
    // and the destructor does not run when the constructor throws,
    // so close the handle here.
    // The message comes from the handle and must be read first.
    std::string msg = getException();
    sqlite3_close_v2(pConn_);
    pConn_ = NULL;
    cpp11::stop("Could not connect to database:\n%s", msg.c_str());
  }
  if (allow_ext) {
    sqlite3_enable_load_extension(pConn_, 1);
  }
}

DbConnection::~DbConnection() {
  if (is_valid()) {
    disconnect();
  }
  // in case this is still lingering for an invalid connection
  release_callback_data();
}

sqlite3* DbConnection::conn() const {
  if (!is_valid()) {
    cpp11::stop("disconnected");
  }
  return pConn_;
}

bool DbConnection::is_valid() const {
  return (pConn_ != NULL);
}

void DbConnection::set_current_result(const DbResult*) const {}

void DbConnection::reset_current_result(const DbResult*) const {}

bool DbConnection::is_current_result(const DbResult*) const {
  return true;
}

void DbConnection::check_connection() const {
  if (!is_valid()) {
    cpp11::stop("Invalid or closed connection");
  }
}

std::string DbConnection::getException() const {
  if (is_valid()) {
    return std::string(sqlite3_errmsg(pConn_));
  } else {
    return std::string();
  }
}

void DbConnection::copy_to(const DbConnectionPtr& pDest) {
  sqlite3_backup* backup =
    sqlite3_backup_init(pDest->conn(), "main", pConn_, "main");

  int rc = sqlite3_backup_step(backup, -1);
  if (rc != SQLITE_DONE) {
    cpp11::stop("Failed to copy all data:\n%s", getException().c_str());
  }
  rc = sqlite3_backup_finish(backup);
  if (rc != SQLITE_OK) {
    cpp11::stop("Could not finish copy:\n%s", getException().c_str());
  }
}

void DbConnection::disconnect() {
  // sqlite3_close_v2() keeps the handle alive while statements remain,
  // so unregister the busy handler before its R callback is released.
  if (pConn_) {
    sqlite3_busy_handler(pConn_, NULL, NULL);
  }
  sqlite3_close_v2(pConn_);
  pConn_ = NULL;
  release_callback_data();
}

bool DbConnection::with_alt_types() const {
  return with_alt_types_;
}

bool DbConnection::check_utf8() const {
  return check_utf8_;
}

void DbConnection::set_busy_handler(SEXP r_callback) {
  check_connection();
  // Also clears a timeout, so that NULL fails immediately as documented.
  sqlite3_busy_handler(pConn_, NULL, NULL);
  release_callback_data();

  if (Rf_isNull(r_callback)) {
    return;
  }

  R_PreserveObject(r_callback);
  busy_callback_ = r_callback;

  if (Rf_isInteger(busy_callback_)) {
    sqlite3_busy_timeout(pConn_, INTEGER(busy_callback_)[0]);
  } else {
    sqlite3_busy_handler(pConn_, busy_callback_helper, busy_callback_);
  }
}

void DbConnection::release_callback_data() {
  if (busy_callback_) {
    R_ReleaseObject(busy_callback_);
    busy_callback_ = NULL;
  }
}

int DbConnection::busy_callback_helper(void* data, int num) {
  SEXP r_callback = reinterpret_cast<SEXP>(data);
  cpp11::function rfun = r_callback;
  int ret = cpp11::as_integers(rfun(num))[0];
  return ret;
}

bool DbConnection::in_transaction() const {
  int status = sqlite3_get_autocommit(pConn_);

  if (status == 0) {
    return true;
  } else {
    return false;
  }
}
