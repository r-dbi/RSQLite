#ifndef __RSQLITE_SQLITE_CONNECTION__
#define __RSQLITE_SQLITE_CONNECTION__

#include <boost/noncopyable.hpp>
#include <boost/shared_ptr.hpp>
#include <mutex>
#include <vector>
#include "sqlite3-cpp.h"
#include "SqliteArrowCoercion.h"

class DbResult;

// Connection ------------------------------------------------------------------

// Reference counted wrapper for a sqlite3* connnection which will keep the
// connection alive as long as there are references to this object alive.

// convenience typedef for shared_ptr to DbConnectionWrapper
class DbConnection;
typedef boost::shared_ptr<DbConnection> DbConnectionPtr;

class DbConnection : boost::noncopyable {
public:
  // Create a new connection handle
  DbConnection(
    const std::string& path,
    bool allow_ext,
    int flags,
    const std::string& vfs = "",
    bool with_alt_types = false,
    bool check_utf8 = false
  );
  ~DbConnection();

public:
  // Get access to the underlying sqlite3*
  sqlite3* conn() const;

  // Is the connection valid?
  bool is_valid() const;

  // Current result set:
  void set_current_result(const DbResult* pResult) const;
  void reset_current_result(const DbResult* pResult) const;
  bool is_current_result(const DbResult* pResult) const;

  // Fail if the connection is invalid
  void check_connection() const;

  // Get the last exception as a string
  std::string getException() const;

  // Copies a database
  void copy_to(const DbConnectionPtr& pDest);

  // Disconnects from a database, releasing an R busy handler at once,
  // and closes it once no Arrow stream reads from it, see add_stream()
  void disconnect();

  // An Arrow stream that reads from the connection keeps its handle open
  // after disconnect(), until the stream drops its result,
  // see SqliteArrowStream.cpp
  void add_stream();
  void remove_stream();

  // Results that R no longer holds, after dbClearResult()
  // or R's garbage collector, while an Arrow stream still holds them:
  // they don't count as in use for dbDisconnect()
  void add_dropped_result(int n);
  long n_dropped_results() const;

  // The values that the column types changed in Arrow chunks
  // that a stream read on another thread from a result that R no longer holds,
  // as from dbGetQueryArrow(), see DbResult::add_thread_coercions():
  // R's main thread raises their warnings at its next call on the connection
  // or on one of its results, see flush_connection_warnings() in R,
  // or when it releases such a stream, see SqliteArrowStream.cpp.
  // Any thread may add them, under a mutex.
  void add_orphan_coercions(std::vector<ArrowCoercion>& coercions);
  void take_orphan_coercions(std::vector<ArrowCoercion>& out);

  bool with_alt_types() const;
  bool check_utf8() const;

  void set_busy_handler(SEXP r_callback);

  bool in_transaction() const;

private:
  // NULL once disconnected
  sqlite3* pConn_;
  // The handle that disconnect() leaves open for the Arrow streams
  sqlite3* pDeferred_;
  int n_streams_;
  long n_dropped_results_;
  const bool with_alt_types_;
  const bool check_utf8_;
  SEXP busy_callback_;
  std::mutex orphan_mutex_;
  std::vector<ArrowCoercion> orphan_coercions_;
  void release_callback_data();
  void close_handle(sqlite3* conn);
  static int busy_callback_helper(void* data, int num);
};

// Continues the jump of an R condition that left an R busy handler
// once the call of SQLite that ran it has returned,
// as a cpp11::unwind_exception, see DbConnection::busy_callback_helper();
// on R's main thread, after each call of SQLite that may wait for a lock
void continue_busy_unwind();
// Before each such call of SQLite on R's main thread:
// fails with an internal error if a jump was left pending,
// and clears it, rather than continue it in an unrelated call
void check_no_busy_unwind();
// Whether an R busy handler runs, inside a call of SQLite,
// which must not change the connection meanwhile
bool busy_handler_running();
// For the C code of the import, see import-file.c
extern "C" int rsqlite_busy_unwind_pending(void);

#endif  // __RSQLITE_SQLITE_CONNECTION__
