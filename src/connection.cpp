#include "pch.h"
#include "RSQLite_types.h"
#include "SqliteArrowStream.h"
#include "SqliteError.h"

extern "C" {
int RS_sqlite_import(
  sqlite3* db,
  const char* zTable, /* table must already exist */
  const char* zFile,
  const char* separator,
  const char* eol,
  int skip
);
}

[[cpp11::register]]
cpp11::external_pointer<DbConnectionPtr> connection_connect(
  const std::string& path,
  const bool allow_ext,
  const int flags,
  const std::string& vfs = "",
  bool with_alt_types = false,
  bool check_utf8 = false
) {
  return with_sqlite_errors([&]() -> SEXP {
    DbConnectionPtr* pConn = new DbConnectionPtr(
      new DbConnection(path, allow_ext, flags, vfs, with_alt_types, check_utf8)
    );

    cpp11::external_pointer<DbConnectionPtr> con(pConn, true);
    R_SetExternalPtrTag(con, connection_tag());
    // The SEXP itself, as cpp11's move constructor of an external_pointer
    // would make a new one without the tag and the finalizer,
    // see result_create()
    return static_cast<SEXP>(con);
  });
}

[[cpp11::register]]
bool connection_valid(cpp11::external_pointer<DbConnectionPtr> con_) {
  DbConnectionPtr* con = con_.get();
  // Saved and restored, also without the tag, as with new("SQLiteConnection")
  // or a connection saved by an RSQLite that didn't tag its connections
  if (con == NULL) {
    return false;
  }
  check_connection_tag(con_);
  return con->get()->is_valid();
}

[[cpp11::register]]
void connection_release(cpp11::external_pointer<DbConnectionPtr> con_) {
  // A stream released on another thread no longer counts
  release_deferred_arrow_streams();
  if (!connection_valid(con_)) {
    Rf_warning("Already disconnected");
    return;
  }

  DbConnectionPtr* con = con_.get();
  // Each result holds a share of the connection,
  // also one that only an Arrow stream still holds
  long n = con_->use_count() - (*con)->n_dropped_results();
  if (n > 1) {
    Rf_warning(
      "There are %ld result in use. The connection will be released when they "
      "are closed",
      n - 1
    );
  }

  con->get()->disconnect();
  // don't release here to make sure a nice error message is delivered
}

// The values that the column types changed in Arrow chunks read
// on another thread from results that R no longer holds,
// see DbConnection::orphan_queue(), as coercions_as_list() gives them,
// or NULL; the connection forgets them.
// Also after dbDisconnect(), and for a connection without its pointer.
[[cpp11::register]]
SEXP connection_take_thread_coercions(SEXP con) {
  if (TYPEOF(con) != EXTPTRSXP || R_ExternalPtrAddr(con) == NULL) {
    return R_NilValue;
  }
  check_connection_tag(con);
  DbConnectionPtr* ptr = static_cast<DbConnectionPtr*>(R_ExternalPtrAddr(con));
  std::vector<ArrowCoercion> coercions;
  (*ptr)->orphan_queue()->take(coercions);
  return coercions_as_list(coercions);
}

[[cpp11::register]]
bool connection_in_transaction(DbConnectionPtr* con) {
  return con->get()->in_transaction();
}

// Whether a statement of `con` is in the middle of reading its rows,
// such as the statement of a stream of dbGetQueryArrow(),
// as SqliteResultImpl::other_statement_reading() checks for a bind:
// dbWriteTableArrow() reads its stream to the end
// before it drops a table that such a statement may read
[[cpp11::register]]
bool connection_statement_reading(DbConnectionPtr* con) {
  sqlite3* conn = con->get()->conn();
  ConnectionMutex lock(conn);
  for (sqlite3_stmt* s = sqlite3_next_stmt(conn, NULL); s != NULL;
       s = sqlite3_next_stmt(conn, s)) {
    if (sqlite3_stmt_busy(s)) {
      return true;
    }
  }
  return false;
}

// Sets SQLite's length limit for strings and blobs of `con` to `n` bytes,
// unless negative, and returns the previous limit; for tests
[[cpp11::register]]
int connection_limit_length(DbConnectionPtr* con, const int n) {
  return sqlite3_limit(con->get()->conn(), SQLITE_LIMIT_LENGTH, n);
}

// Quoting

// Transactions

// Specific functions

[[cpp11::register]]
void connection_copy_database(DbConnectionPtr* from, DbConnectionPtr* to) {
  with_sqlite_errors([&] { (*from)->copy_to(*to); });
}

[[cpp11::register]]
bool connection_import_file(
  DbConnectionPtr* con,
  const std::string& name,
  const std::string& value,
  const std::string& sep,
  const std::string& eol,
  const int skip
) {
  check_no_busy_unwind();
  // A jump out of the busy handler makes it return 0 at once,
  // see rsqlite_busy_unwind_pending() in import-file.c
  const int ok = RS_sqlite_import(
    con->get()->conn(),
    name.c_str(),
    value.c_str(),
    sep.c_str(),
    eol.c_str(),
    skip
  );
  continue_busy_unwind();
  return !!ok;
}

[[cpp11::register]]
void set_busy_handler(DbConnectionPtr* con, SEXP r_callback) {
  con->get()->set_busy_handler(r_callback);
}
