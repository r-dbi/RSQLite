#include "pch.h"
#include "DbConnection.h"
#include "MainThread.h"
#include "SqliteError.h"
#include <csetjmp>
#include <stdexcept>

namespace {

// The continuation of an R condition that left an R busy handler by a jump,
// see busy_callback_helper(), made when R loads the package
SEXP busy_unwind_token = NULL;
// Set from the jump until continue_busy_unwind() continues it
bool busy_unwind_pending = false;
// The R busy handlers that run, see busy_handler_running():
// one may call SQLite, which calls another
int busy_handlers_active = 0;

struct BusyCall {
  SEXP callback;
  int num;
  int result;
};

// The handler's value is a number or a logical, which SQLite takes as an int;
// other values fail with an R error, which becomes a jump as any other
SEXP busy_call_body(void* data) {
  BusyCall* call = static_cast<BusyCall*>(data);
  SEXP num = PROTECT(Rf_ScalarInteger(call->num));
  SEXP expr = PROTECT(Rf_lang2(call->callback, num));
  SEXP value = PROTECT(Rf_eval(expr, R_GlobalEnv));
  const int type = TYPEOF(value);
  int result = NA_INTEGER;
  if ((type == INTSXP || type == REALSXP || type == LGLSXP) &&
      Rf_xlength(value) == 1) {
    result = Rf_asInteger(value);
  }
  if (result == NA_INTEGER) {
    Rf_errorcall(
      R_NilValue,
      "A busy handler must return a single number or logical that isn't NA."
    );
  }
  call->result = result;
  UNPROTECT(3);
  return R_NilValue;
}

// Ends the jump in run_busy_handler(), as cpp11::unwind_protect() does
void busy_call_cleanup(void* data, Rboolean jump) {
  if (jump) {
    std::longjmp(*static_cast<std::jmp_buf*>(data), 1);
  }
}

// No C++ objects live here: the jump of an R condition ends at setjmp()
int run_busy_handler(SEXP callback, int num) {
  BusyCall call = { callback, num, 0 };
  std::jmp_buf jmpbuf;
  if (setjmp(jmpbuf)) {
    --busy_handlers_active;
    busy_unwind_pending = true;
    return 0;
  }
  ++busy_handlers_active;
  R_UnwindProtect(
    busy_call_body,
    &call,
    busy_call_cleanup,
    &jmpbuf,
    busy_unwind_token
  );
  --busy_handlers_active;
  return call.result;
}

}  // namespace

[[cpp11::init]]
void init_busy_unwind(DllInfo* dll) {
  (void)dll;
  busy_unwind_token = R_MakeUnwindCont();
  R_PreserveObject(busy_unwind_token);
}

void continue_busy_unwind() {
  if (on_main_thread() && busy_unwind_pending) {
    busy_unwind_pending = false;
    throw cpp11::unwind_exception(busy_unwind_token);
  }
}

// A jump that a call of SQLite left pending belongs to that call:
// it is never continued by an unrelated one, see continue_busy_unwind()
void check_no_busy_unwind() {
  if (on_main_thread() && busy_unwind_pending) {
    busy_unwind_pending = false;
    throw std::logic_error(
      "RSQLite internal error: a jump out of a busy handler was left pending."
    );
  }
}

extern "C" int rsqlite_busy_unwind_pending(void) {
  return on_main_thread() && busy_unwind_pending;
}

bool busy_handler_running() {
  return busy_handlers_active > 0 && on_main_thread();
}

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
  check_no_busy_unwind();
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
  if (rc != SQLITE_DONE && busy_unwind_pending) {
    sqlite3_backup_finish(backup);
    continue_busy_unwind();
  }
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

void DbConnection::add_orphan_coercions(
  std::vector<ArrowCoercion>& coercions
) {
  std::lock_guard<std::mutex> lock(orphan_mutex_);
  orphan_coercions_
    .insert(orphan_coercions_.end(), coercions.begin(), coercions.end());
  coercions.clear();
}

void DbConnection::take_orphan_coercions(std::vector<ArrowCoercion>& out) {
  std::lock_guard<std::mutex> lock(orphan_mutex_);
  out.insert(out.end(), orphan_coercions_.begin(), orphan_coercions_.end());
  orphan_coercions_.clear();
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

// Called by SQLite inside sqlite3_step() and the other calls that wait
// for a lock, with the connection's mutex held:
// nothing may leave it by a jump or an exception, see #941.
// An R condition that leaves the R handler by a jump,
// such as a message() caught by a tryCatch() further out,
// or an R error of a value that isn't a number,
// ends here: the call of SQLite fails with SQLITE_BUSY,
// and the jump goes on once it has returned, see continue_busy_unwind().
// Until then, the handler isn't called again.
// On a thread other than R's main thread, where an Arrow stream may be read,
// R can't be called: the step fails with SQLITE_BUSY at once,
// as after dbDisconnect().
// A busy timeout calls no R code and waits there too.
int DbConnection::busy_callback_helper(void* data, int num) {
  if (!on_main_thread() || busy_unwind_pending) {
    return 0;
  }
  return run_busy_handler(reinterpret_cast<SEXP>(data), num);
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
