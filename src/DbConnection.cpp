#include "pch.h"
#include "DbConnection.h"
#include "MainThread.h"
#include "SqliteError.h"

DbConnection::DbConnection(
  const std::string& path,
  const bool allow_ext,
  const int flags,
  const std::string& vfs,
  bool with_alt_types,
  bool check_utf8
)
    : pConn_(NULL),
      pDeferred_(NULL),
      n_streams_(0),
      n_dropped_results_(0),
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
    // The message and the code come from the handle and must be read first.
    SqliteError error = SqliteError::from_connection(
      "Could not connect to database:\n" + getException(),
      pConn_,
      rc
    );
    sqlite3_close_v2(pConn_);
    pConn_ = NULL;
    throw error;
  }
  if (allow_ext) {
    sqlite3_enable_load_extension(pConn_, 1);
  }
}

DbConnection::~DbConnection() {
  // No stream reads from it anymore, as each holds a share of it
  if (is_valid()) {
    disconnect();
  }
  if (pDeferred_ != NULL) {
    close_handle(pDeferred_);
    pDeferred_ = NULL;
  }
  // in case this is still lingering for an invalid connection
  release_callback_data();
}

sqlite3* DbConnection::conn() const {
  check_connection();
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
  check_connection();
  sqlite3* dest = pDest->conn();
  sqlite3_backup* backup = sqlite3_backup_init(dest, "main", pConn_, "main");
  if (backup == NULL) {
    // SQLite reports the error on the destination,
    // for instance when it is the same connection as the source.
    throw SqliteError::from_connection(
      std::string("Could not start copy:\n") + sqlite3_errmsg(dest),
      dest,
      sqlite3_errcode(dest)
    );
  }

  int rc = sqlite3_backup_step(backup, -1);
  if (rc != SQLITE_DONE) {
    // sqlite3_backup_step() doesn't set the error code on the connection,
    // so the code comes from its return value.
    SqliteError error("Failed to copy all data:\n" + getException(), rc);
    // Releases the backup and its locks; the message was read above.
    sqlite3_backup_finish(backup);
    throw error;
  }
  rc = sqlite3_backup_finish(backup);
  if (rc != SQLITE_OK) {
    // sqlite3_backup_finish() sets the error code on the destination only.
    throw SqliteError("Could not finish copy:\n" + getException(), rc);
  }
}

void DbConnection::disconnect() {
  // The statements of open results, also those that a stream reads,
  // can still step the handle, which stays open or a zombie until they are
  // finalized: they get SQLITE_BUSY at once rather than call R code.
  // The R handler is released now, so that it holds nothing alive;
  // a busy timeout calls no R code and stays.
  if (busy_callback_ && !Rf_isInteger(busy_callback_)) {
    sqlite3_busy_handler(pConn_, NULL, NULL);
  }
  release_callback_data();
  if (n_streams_ > 0) {
    // Until the last stream drops its result
    pDeferred_ = pConn_;
  } else {
    close_handle(pConn_);
  }
  pConn_ = NULL;
}

void DbConnection::close_handle(sqlite3* conn) {
  sqlite3_close_v2(conn);
}

void DbConnection::add_stream() {
  ++n_streams_;
}

// sqlite3_close_v2() completes once the statements are finalized,
// such as that of the stream's result right after this
void DbConnection::remove_stream() {
  if (--n_streams_ == 0 && pDeferred_ != NULL) {
    close_handle(pDeferred_);
    pDeferred_ = NULL;
  }
}

void DbConnection::add_dropped_result(const int n) {
  n_dropped_results_ += n;
}

long DbConnection::n_dropped_results() const {
  return n_dropped_results_;
}

bool DbConnection::with_alt_types() const {
  return with_alt_types_;
}

bool DbConnection::check_utf8() const {
  return check_utf8_;
}

void DbConnection::set_busy_handler(SEXP r_callback) {
  check_connection();
  release_callback_data();

  if (!Rf_isNull(r_callback)) {
    R_PreserveObject(r_callback);
    busy_callback_ = r_callback;
  }

  if (busy_callback_ && Rf_isInteger(busy_callback_)) {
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

// On a thread other than R's main thread, where an Arrow stream may be read,
// R can't be called: the step fails with SQLITE_BUSY at once,
// as after dbDisconnect().
// A busy timeout calls no R code and waits there too.
int DbConnection::busy_callback_helper(void* data, int num) {
  if (!on_main_thread()) {
    return 0;
  }
  SEXP r_callback = reinterpret_cast<SEXP>(data);
  cpp11::function rfun = r_callback;
  int ret = cpp11::as_integers(rfun(num))[0];
  return ret;
}

bool DbConnection::in_transaction() const {
  check_connection();
  int status = sqlite3_get_autocommit(pConn_);

  if (status == 0) {
    return true;
  } else {
    return false;
  }
}
